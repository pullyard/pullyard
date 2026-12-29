import Foundation
import SwiftUI

/// What the New task form hands over.
struct PipelineDraft {
    var text: String
    /// Folder the project was opened on.
    var project: String
    var kind: PipelineKind
    var profileID: String?
    var ticket: String?
    /// CLI model name per `PipelineStep.rawValue`; a missing step uses the user's default.
    var models: [String: String] = [:]
    /// A checkout that already exists, also the project folder itself. Nil makes a new worktree.
    var worktree: String?
    /// Runs to the end without asking.
    var auto = true
}

/// Marks a chat tab as one step of a run. Such a tab is shown on the task's screen, not among the open sessions.
struct PipelineTabRef: Equatable {
    let run: UUID
    let step: PipelineStep
}

/// Runs the pipelines: feeds events to `PipelineMachine`, saves the result, then carries out the
/// effects one after another per run. That order is what keeps a single agent on the code.
@Observable
@MainActor
final class PipelineCenter {
    static let shared = PipelineCenter()

    private(set) var runs: [PipelineRun] = []
    private(set) var errors: [UUID: String] = [:]
    /// The New task form is on screen.
    var composing = false { didSet { if !composing { draft = nil } } }
    /// What the form starts with when it was opened from elsewhere, e.g. a Jira ticket.
    private(set) var draft: PipelineDraft?
    /// Tests have no notification centre.
    @ObservationIgnored var notifies = true
    var selectedRunID: UUID?
    private(set) var selectedStageID: UUID?
    /// A step the user clicked that `selectedStageID` can't express: it has no chat yet, or the run is already past it.
    private(set) var peekStep: PipelineStep?
    /// Steps the user is being asked about.
    var confirmRetry: PipelineStep?
    var confirmSkip: PipelineStep?
    var archiveRequest: PipelineArchiveRequest?
    /// Tasks whose leftovers are being deleted.
    private(set) var archiving: Set<UUID> = []
    private(set) var archivingSessions: Set<String> = []
    private var tabs: [UUID: ClaudeTab] = [:]
    /// Ordinary chats that went on from a task.
    private var talks: [UUID: ClaudeTab] = [:]

    @ObservationIgnored private weak var workspace: ClaudeWorkspace?
    @ObservationIgnored private let store: PipelineStore
    @ObservationIgnored private let helper: String?
    @ObservationIgnored private var work: [UUID: Task<Void, Never>] = [:]
    /// Stages whose process is being ended on purpose, so its exit is no failure.
    @ObservationIgnored private var closing: Set<UUID> = []
    @ObservationIgnored private var cliSupported = false

    init(store: PipelineStore = PipelineStore(), helper: String? = StackNotesMCP.helperPath) {
        self.store = store
        self.helper = helper
    }

    func attach(_ ws: ClaudeWorkspace) {
        guard workspace == nil else { return }
        workspace = ws
        runs = store.loadAll()
        for run in runs {
            guard let stage = run.currentStage, let pid = stage.pid, let started = stage.processStarted else { continue }
            work[run.id] = Task { await PipelineProcess.endOrphan(pid, started: started) }
        }
    }

    // MARK: Looking

    /// A task works while the user may be away, so the Mac must not fall asleep.
    var runsAlone: Bool { runs.contains { $0.isAuto && [.running, .checking].contains($0.state) } }

    var selectedRun: PipelineRun? { runs.first { $0.id == selectedRunID } }

    /// The stage whose chat is on screen.
    func shownStage(_ run: PipelineRun) -> PipelineStage? { selectedStageID.flatMap { run.stage($0) } ?? run.currentStage }

    func tab(for stage: PipelineStage, in run: PipelineRun) -> ClaudeTab? { tabs[stage.id] }

    func needsYou(_ run: PipelineRun) -> Bool {
        if run.state == .waiting { return true }
        guard run.state == .running, let chat = run.currentStage.flatMap({ tabs[$0.id]?.chat }) else { return false }
        return chat.pendingCount > 0 || chat.budgetPaused
    }

    func open(_ run: UUID) { show(stage: nil, in: run) }

    func show(stage: UUID?, in run: UUID) {
        guard let r = runs.first(where: { $0.id == run }) else { return }
        let target = stage.flatMap { r.stage($0) } ?? r.currentStage
        let tab = target.flatMap { ensureTab(for: $0, in: r) }
        workspace?.selectedTabID = tab?.id
        composing = false
        peekStep = nil
        selectedRunID = run
        selectedStageID = stage == r.currentStage?.id ? nil : stage
    }

    /// The attempt that belongs to the step the run is at.
    func stageOfStep(_ run: PipelineRun) -> PipelineStage? { run.stages.last { $0.step == run.step } }

    /// The attempt whose chat the task's screen shows.
    func displayedStage(_ run: PipelineRun) -> PipelineStage? {
        if let peekStep { return run.stages.last { $0.step == peekStep } }
        return selectedStageID.flatMap { run.stage($0) } ?? stageOfStep(run)
    }

    func displayedStep(_ run: PipelineRun) -> PipelineStep {
        peekStep ?? (selectedStageID == nil ? run.step : displayedStage(run)?.step ?? run.step)
    }

    /// The agent waits for an answer or a permission in its chat.
    func isAsking(_ run: PipelineRun) -> Bool {
        run.state == .running && stageOfStep(run).flatMap { tab(for: $0, in: run) }?.needsAttention == true
    }

    func select(_ step: PipelineStep, in run: PipelineRun) {
        if step == run.step { open(run.id) } else if let stage = run.stages.last(where: { $0.step == step }) { display(stage, in: run) } else { peekStep = step }
    }

    /// `selectedStageID` treats the newest stage as "follow the run". When the run is already at another
    /// step (Ready, or a used-up limit), the step has to be remembered.
    func display(_ stage: PipelineStage, in run: PipelineRun) {
        show(stage: stage.id, in: run.id)
        if stage.id == run.currentStage?.id, stage.step != run.step { peekStep = stage.step }
    }

    /// The workspace selected a tab by itself (a notification, the menu bar, an ordinary session).
    func selectionChanged(to tab: ClaudeTab) {
        composing = false
        peekStep = nil
        guard let ref = tab.pipeline, let run = runs.first(where: { $0.id == ref.run }) else {
            selectedRunID = nil
            selectedStageID = nil
            return
        }
        selectedRunID = run.id
        if let current = run.currentStage, tabs[current.id] === tab { selectedStageID = nil } else {
            selectedStageID = run.stages.last { tabs[$0.id] === tab }?.id
        }
    }

    /// Opens the task a past session belongs to, so that it never continues without its limits.
    func openStage(session: String) -> ClaudeTab? {
        guard !session.isEmpty else { return nil }
        for run in runs {
            guard let stage = run.stages.last(where: { $0.sessionID == session }) else { continue }
            show(stage: stage.id, in: run.id)
            return tabs[stage.id]
        }
        return nil
    }

    func showDiff(_ run: UUID) {
        open(run)
        UserDefaults.standard.set(InspectorTab.changes.rawValue, forKey: InspectorTab.pipelineKey)
        workspace?.showInspector = true
        if let tab = workspace?.selectedTab { Task { await tab.git.refresh() } }
    }

    // MARK: Writing to a task

    /// The step whose agent the user goes on with: it knows most about the code.
    func talkSource(_ run: PipelineRun) -> PipelineStage? {
        let known = run.stages.filter { $0.sessionID != nil }
        return known.last { $0.step == .build } ?? known.last
    }

    /// While an agent of the task works, its own chat is the place to write.
    func canTalk(_ run: PipelineRun) -> Bool { (run.state == .ready || run.isPaused) && talkSource(run) != nil }

    /// Goes on with the task in an ordinary chat, without the limits of a step.
    func talk(_ text: String, run id: UUID) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !archiving.contains(id), let run = runs.first(where: { $0.id == id }), canTalk(run), let ws = workspace else { return }
        errors[id] = nil
        let title = "Chat · \(run.title)"
        let open = talks[id].flatMap { tab in ws.tabs.contains { $0 === tab } ? tab : nil }
        if let tab = open ?? run.talkSession.flatMap({ ws.reopenChat($0, folder: run.worktree, title: title, configDir: configDir(run)) }) {
            talks[id] = tab
            ws.selectedTabID = tab.id
            ws.send(text, to: tab)
            return
        }
        guard let source = talkSource(run)?.sessionID, SessionRewind.sessionFile(id: source, configDir: configDir(run)) != nil else {
            errors[id] = "The agent’s chat is no longer on this Mac. Start a new session in \(run.worktree)."
            return
        }
        talks[id] = ws.forkChat(of: source, folder: run.worktree, title: title, configDir: configDir(run), prompt: PipelinePrompts.talk(text, run: run)) { [weak self] sid in
            guard let self, let i = self.runs.firstIndex(where: { $0.id == id }) else { return }
            self.runs[i].talkSession = sid
            try? self.store.save(self.runs[i])
        }
    }

    func openPullRequest(_ id: UUID) {
        guard let run = runs.first(where: { $0.id == id }) else { return }
        Task {
            let folder = run.worktree
            let (branch, target, remote) = await Task.detached(priority: .userInitiated) {
                (Git.run(["branch", "--show-current"], in: folder, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines),
                 SessionWorktree.defaultBranch(in: folder), Git.remote(folder))
            }.value
            talk(PipelinePrompts.pullRequest(run: run, branch: branch.isEmpty ? run.branch ?? "HEAD" : branch, target: target, remote: remote), run: id)
        }
    }

    // MARK: Acting

    func compose(_ draft: PipelineDraft) {
        self.draft = draft
        composing = true
    }

    func clearError(_ run: UUID) { errors[run] = nil }

    func send(_ event: PipelineEvent, to run: UUID) {
        guard !archiving.contains(run) else { return }
        errors[run] = nil
        // Two agents must not change the same code: the chat the user went on in counts too.
        switch event {
        case .resume, .retry:
            if let tab = talks[run], [.working, .waiting].contains(tab.state) {
                errors[run] = "The chat “\(tab.title)” is still working on this code. Wait for it or stop it first."
                return
            }
        default: break
        }
        do { try apply(event, to: run) } catch { errors[run] = error.localizedDescription }
    }

    func approvePlan(_ run: UUID) {
        guard let r = runs.first(where: { $0.id == run }) else { return }
        send(.approvePlan(file: r.plan.flatMap { PipelinePlanFile.check(URL(fileURLWithPath: $0.path)) }), to: run)
    }

    func setAuto(_ on: Bool, run: UUID) {
        send(.setAuto(on), to: run)
        guard let r = runs.first(where: { $0.id == run }), r.state == .running, let stage = r.currentStage else { return }
        tabs[stage.id]?.chat?.setUnattended(on)
    }

    /// Looks at what the task left behind, then asks.
    func askArchive(_ id: UUID, from place: PipelineArchiveRequest.Place) {
        guard !archiving.contains(id), runs.contains(where: { $0.id == id }) else { return }
        Task {
            guard let left = await leftovers(id), let run = runs.first(where: { $0.id == id }) else { return }
            archiveRequest = PipelineArchiveRequest(subject: .task(id), title: run.title, stopping: run.canStop, left: left, place: place)
        }
    }

    private func leftovers(_ id: UUID) async -> PipelineLeftovers? {
        guard let run = runs.first(where: { $0.id == id }) else { return nil }
        let own = Set(run.stages.compactMap { tabs[$0.id].map(ObjectIdentifier.init) } + [talks[id].map(ObjectIdentifier.init)].compactMap { $0 })
        let sessions = Set(run.stages.compactMap(\.sessionID) + [run.talkSession].compactMap { $0 }), config = configDir(run), files = store.folder(id)
        let others = others(besides: sessions, run: id) { own.contains(ObjectIdentifier($0)) }
        return await Task.detached(priority: .userInitiated) {
            PipelineCleanup.scan(run, files: files, chats: sessions.sorted().compactMap { SessionRewind.sessionFile(id: $0, configDir: config) }, others: others)
        }.value
    }

    private func others(besides sessions: Set<String>, run: UUID? = nil, own: (ClaudeTab) -> Bool) -> PipelineCleanup.Others {
        let tabs = (workspace?.tabs ?? []).filter { $0.pipeline == nil && !own($0) && !sessions.contains($0.sessionId) }
        return .init(folders: runs.filter { $0.id != run }.map(\.worktree) + tabs.flatMap { [$0.folder, $0.git.path] },
                     openChats: tabs.compactMap { workspace?.sessionsByID[$0.sessionId]?.file },
                     chatFolders: (workspace?.sessionsByID.values.filter { !sessions.contains($0.id) } ?? []).map(\.cwd))
    }

    /// Stops the task and deletes everything it made. `keepCode` leaves its worktree.
    private func archive(_ id: UUID, keepCode: Bool, force: Bool, asked: PipelineLeftovers) {
        guard archiving.insert(id).inserted else { return }
        archiveRequest = nil
        errors[id] = nil
        try? apply(.stop, to: id)
        let before = work[id]
        Task {
            defer { archiving.remove(id) }
            await before?.value
            await work[id]?.value
            let talk = runs.first { $0.id == id }?.talkSession
            for tab in workspace?.tabs.filter({ $0.pipeline?.run == id || $0 === talks[id] || talk != nil && $0.sessionId == talk }) ?? [] {
                guard await stop(tab) else { errors[id] = "The agent’s process could not be stopped, so nothing was deleted."; return }
                workspace?.close(tab)
            }
            // The agent may have made more since the question.
            guard let left = await leftovers(id) else { return }
            if let problem = await Task.detached(priority: .userInitiated, operation: { PipelineCleanup.delete(left, keepCode: keepCode, force: force, asked: asked) }).value {
                errors[id] = problem
                return
            }
            for stage in runs.first(where: { $0.id == id })?.stages ?? [] { tabs[stage.id] = nil }
            runs.removeAll { $0.id == id }
            work[id] = nil
            talks[id] = nil
            errors[id] = nil
            if selectedRunID == id { selectedRunID = nil; selectedStageID = nil }
            await workspace?.reloadProjects()
        }
    }

    /// The task a chat is a step of.
    func task(of session: String) -> PipelineRun? { runs.first { $0.talkSession == session || $0.stages.contains { $0.sessionID == session } } }

    /// The same for an ordinary chat. A chat that belongs to a task archives the whole task.
    func askArchive(_ session: ClaudeSessionInfo) {
        if let run = task(of: session.id) { return askArchive(run.id, from: .sessions) }
        guard !archivingSessions.contains(session.id) else { return }
        Task {
            let left = await leftovers(session, shown: workspace?.tab(forSession: session.id)?.git.path)
            let busy = workspace?.tab(forSession: session.id).map { [.working, .waiting].contains($0.state) } ?? false
            archiveRequest = PipelineArchiveRequest(subject: .session(session), title: AgentSessionPrefs.shared.title(session), stopping: busy, left: left, place: .sessions)
        }
    }

    private func leftovers(_ s: ClaudeSessionInfo, shown: String?) async -> PipelineLeftovers {
        let tab = workspace?.tab(forSession: s.id)
        let others = others(besides: [s.id]) { $0 === tab }
        let until = tab?.running == true ? Date.distantFuture : s.modified.addingTimeInterval(3600)
        return await Task.detached(priority: .userInitiated) {
            PipelineCleanup.scan(folder: s.cwd, shown: shown, since: PipelineCleanup.began(s.file) ?? s.modified, until: until, files: nil, chats: [s.file], others: others)
        }.value
    }

    func archive(_ request: PipelineArchiveRequest, keepCode: Bool) {
        // Changes made after the question are never deleted unasked.
        let force = request.left.asksAboutCode && !keepCode
        switch request.subject {
        case .task(let id): archive(id, keepCode: keepCode, force: force, asked: request.left)
        case .session(let s): archive(s, keepCode: keepCode, force: force, asked: request.left)
        }
    }

    private func archive(_ s: ClaudeSessionInfo, keepCode: Bool, force: Bool, asked: PipelineLeftovers) {
        guard archivingSessions.insert(s.id).inserted else { return }
        archiveRequest = nil
        Task {
            defer { archivingSessions.remove(s.id) }
            var problem: String?
            var stopped = true
            // The tab is closed before anything is deleted.
            let shown = workspace?.tab(forSession: s.id)?.git.path
            if let tab = workspace?.tab(forSession: s.id) {
                stopped = await stop(tab)
                if stopped { workspace?.close(tab) } else { problem = "The agent’s process could not be stopped, so nothing was deleted." }
            }
            if stopped {
                let left = await leftovers(s, shown: shown)
                problem = await Task.detached(priority: .userInitiated) { PipelineCleanup.delete(left, keepCode: keepCode, force: force, asked: asked) }.value
            }
            if problem == nil { AgentSessionPrefs.shared.setArchived(s.id, false) }
            await workspace?.reloadProjects()
            if let problem {
                let failed = NSAlert()
                failed.messageText = "Couldn’t archive “\(AgentSessionPrefs.shared.title(s))”"
                failed.informativeText = problem
                failed.runModal()
            }
        }
    }

    /// Why a task can't start in this checkout: only one agent may change it at a time.
    func busy(_ folder: String) -> String? {
        let path = PipelineRolePolicy.real(folder)
        if let run = runs.first(where: { $0.state != .ready && $0.kind != .reviewOnly && PipelineRolePolicy.real($0.worktree) == path }) {
            return "The task “\(run.title)” already works in this folder. Finish or archive it first."
        }
        if let tab = workspace?.tabs.first(where: { $0.pipeline == nil && [.working, .waiting].contains($0.state) && PipelineRolePolicy.real($0.folder) == path }) {
            return "The session “\(tab.title)” is working in this folder. Wait for it or stop it first."
        }
        return nil
    }

    func create(_ draft: PipelineDraft) async -> String? {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "Describe the task first." }
        do {
            try await checkCLI()
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
            let title = line.count > 70 ? String(line.prefix(69)) + "…" : line
            let folder: String
            if let chosen = draft.worktree {
                if draft.kind != .reviewOnly, let problem = busy(chosen) { return problem }
                folder = chosen
            } else if draft.kind == .reviewOnly { folder = draft.project } else {
                folder = try await SessionWorktree.create(from: draft.project, title: title, fresh: true).get()
            }
            let kind = draft.kind
            let start = try await Task.detached(priority: .userInitiated) { try PipelineWorkFiles.start(kind: kind, folder: folder) }.value
            let ticket = draft.ticket ?? text.range(of: #"\b[A-Z][A-Z0-9]+-[0-9]+\b"#, options: .regularExpression).map { String(text[$0]) }
            let run = PipelineRun(title: title, brief: text, ticket: ticket, kind: kind, project: draft.project, worktree: folder,
                                  branch: start.git.branch.map { $0.replacingOccurrences(of: "refs/heads/", with: "") },
                                  // In a checkout with older uncommitted changes, only what the agents do belongs to the task.
                                  baseCommit: draft.worktree == nil || kind == .reviewOnly ? start.base : nil, baseTree: start.tree, profileID: draft.profileID, models: draft.models, auto: draft.auto)
            try store.save(run)
            runs.insert(run, at: 0)
            try apply(.start, to: run.id)
            open(run.id)
            UserDefaults.standard.set(InspectorTab.pipeline.rawValue, forKey: InspectorTab.pipelineKey)
            workspace?.showInspector = true
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Engine

    private func apply(_ event: PipelineEvent, to id: UUID) throws {
        guard let i = runs.firstIndex(where: { $0.id == id }) else { return }
        let (next, effects) = try PipelineMachine.apply(event, to: runs[i])
        try store.save(next)
        runs[i] = next
        guard !effects.isEmpty else { return }
        enqueue(id) { [weak self] in
            for effect in effects { await self?.perform(effect, run: id) }
        }
    }

    private func enqueue(_ run: UUID, _ body: @escaping @MainActor () async -> Void) {
        let previous = work[run]
        work[run] = Task {
            await previous?.value
            await body()
        }
    }

    /// The run and stage, if the stage is still the one that should be working.
    private func live(_ run: UUID, _ stage: UUID) -> (PipelineRun, PipelineStage)? {
        guard let r = runs.first(where: { $0.id == run }), r.state == .running, let s = r.currentStage, s.id == stage, s.isActive else { return nil }
        return (r, s)
    }

    private func perform(_ effect: PipelineEffect, run id: UUID) async {
        guard let run = runs.first(where: { $0.id == id }) else { return }
        do {
            switch effect {
            case .launch(let stage, let session, let message):
                await launch(stage, run: id, session: session, message: message)
            case .nudge(let stage):
                await launch(stage, run: id, session: run.stage(stage)?.sessionID, message: PipelinePrompts.reminder)
            case .terminate(let stage):
                if !(await close(stage)) { errors[id] = "The agent’s process could not be stopped. Quit PullYard before you go on." }
            case .finish(let stage):
                let chat = tabs[stage]?.chat
                for _ in 0..<100 where chat?.busy == true && live(id, stage) != nil { try? await Task.sleep(for: .milliseconds(300)) }
                await end(stage, run: id)
            case .observe(let stage):
                await end(stage, run: id)
            case .answer(let stage, _, let text):
                tabs[stage]?.chat?.send(text)
            case .restore(let tree):
                let folder = run.worktree
                let now = try await Task.detached { try PipelineSnapshot.restore(tree, in: folder) }.value
                try apply(.restored(tree: now), to: id)
                await refreshGit(run)
            case .checkReady:
                let folder = run.worktree
                let tree = await Task.detached { try? PipelineSnapshot.tree(in: folder) }.value
                try apply(.snapshot(tree: tree), to: id)
            case .needsUser(let gate):
                notify(run, .agentInput, gate.message)
            case .ready:
                await refreshGit(run)
                notify(run, .agentFinished, run.kind == .reviewOnly ? "The review is done." : "The changes are ready for you to look at.")
            }
        } catch {
            errors[id] = error.localizedDescription
        }
    }

    private func notify(_ run: PipelineRun, _ kind: NotifyKind, _ text: String) {
        guard notifies, let stage = run.currentStage, let tab = ensureTab(for: stage, in: run) else { return }
        if workspace?.isWatching(tab) == true { return }
        AgentNotifier.post(tab: tab.id, kind: kind, title: run.title, body: AgentNotifier.snippet(text))
    }

    private func refreshGit(_ run: PipelineRun) async {
        if let tab = run.currentStage.flatMap({ tabs[$0.id] }) { await tab.git.refresh() }
    }

    // MARK: A stage's agent

    private func launch(_ stageID: UUID, run id: UUID, session: String?, message: String?) async {
        guard live(id, stageID) != nil else { return }
        do {
            for tab in workspace?.tabs.filter({ $0.pipeline?.run == id }) ?? [] {
                guard await stop(tab) else { throw PipelineError(message: "The previous agent is still running, so the next one was not started.") }
            }
            try await checkCLI()
            guard let helper else { throw PipelineError(message: "PullYard’s helper is missing. Install PullYard again.") }
            guard let (run, stage) = live(id, stageID), let role = PipelineAgentRole(rawValue: stage.step.rawValue) else { return }
            let folder = store.folder(id)
            let handoff = run.handoff(for: stage)
            let ready = try await Task.detached(priority: .userInitiated) {
                try PipelineWorkFiles.prepare(run: run, handoff: handoff, folder: folder)
            }.value
            guard live(id, stageID) != nil else { return }

            let known = session.flatMap { SessionRewind.sessionFile(id: $0, configDir: configDir(run)) == nil ? nil : $0 }
            guard let tab = launchTab(for: stage, in: run, session: known), let chat = tab.chat else {
                throw PipelineError(message: "The chat for this step could not be opened.")
            }
            let place = PipelineStagePlace(worktree: ready.root, scratch: ready.scratch, testerFollows: run.kind.steps.contains(.test) && !run.skipped.contains(.test))
            var policy = try PipelineRolePolicy.launch(role: role, token: stage.token, place: place, guardFolder: folder.appendingPathComponent("guard", isDirectory: true), helper: helper, unattended: run.isAuto)
            if !role.runsCommands { policy.args += ["--add-dir", ready.scratch] }
            policy.args += ["--append-system-prompt", PipelinePrompts.role(stage.step, auto: run.isAuto, full: PipelineFullCheck.find(in: ready.root), freeGB: PipelinePrompts.freeGB()) + PipelinePrompts.files(ready, step: stage.step)]
            PipelineAgentRegistry.shared.revoke(stage.token)
            PipelineAgentRegistry.shared.register(token: stage.token, role: role, place: place) { [weak self] json in
                // Nil means accepted, so it must not fall through to a default text.
                guard let self else { return "PullYard is closing." }
                return self.receive(json, stage: stageID, run: id)
            }
            closing.remove(stageID)
            tab.loadPendingHistory()
            chat.launchPolicy = policy
            chat.locked = false
            chat.onTurnFinished = { [weak self] in self?.turnFinished(stageID, run: id) }
            chat.onInterrupt = { [weak self] in self?.send(.stop, to: id) }
            chat.onExit = { [weak self] in self?.exited(stageID, run: id) }
            chat.onSessionId = { [weak self, weak tab] sid in
                tab?.sessionId = sid
                AgentSessionPrefs.shared.rename(sid, to: "\(stage.step.agent) · \(run.title)")
                try? self?.apply(.session(stage: stageID, id: sid), to: id)
            }
            let defaults = AgentDefaults.shared
            let resumed = known != nil && stage.treeBefore != nil && message == nil
            chat.start(resume: known, model: run.models[stage.step.rawValue] ?? defaults.modelArgument, effort: defaults.effortArgument, mode: nil,
                       initialPrompt: message ?? (resumed ? PipelinePrompts.goOn : PipelinePrompts.handoff(handoff, run: run, files: ready)))
            guard chat.running else { throw PipelineError(message: chat.lastError ?? "Claude Code did not start.") }
            try apply(.launched(stage: stageID, .init(sessionID: known, pid: chat.pid, processStarted: PipelineProcess.started(chat.pid), tree: ready.tree, git: ready.git)), to: id)
        } catch {
            _ = await close(stageID)
            do { try apply(.ended(stage: stageID, .init(failure: error.localizedDescription)), to: id) } catch { errors[id] = error.localizedDescription }
        }
    }

    private func receive(_ json: [String: Any], stage: UUID, run: UUID) -> String? {
        guard let (r, s) = live(run, stage) else { return "This stage is over, so its report was not taken. Stop working." }
        do {
            let scenarios = r.handoff(for: s).scenarios
            let built = s.step == .test ? r.provenByBuilder(tree: s.treeBefore) : []
            var report = try PipelineReport.parse(step: s.step, json: json, proven: !built.isEmpty || s.step == .test && r.lastReport(.test)?.checks.contains { $0.passed && $0.confirmed } == true)
            report.add(built: built, scenarios: scenarios)
            if s.step == .test, let last = r.stages.last(where: { $0.step == .test && $0.report != nil }) {
                report.keep(from: last.report, round: last.round, scenarios: scenarios)
            }
            if let problem = Self.uncovered(report, scenarios: scenarios) { return problem }
            try apply(.report(stage: stage, report), to: run)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A test the Builder ran before its last edit proves nothing about the final code.
    static func afterLastEdit(_ items: [ChatItem]) -> [ChatItem] {
        let edit = items.lastIndex { item in
            if case .tool(let call) = item { return ["Edit", "MultiEdit", "Write", "NotebookEdit"].contains(call.name) }
            return false
        }
        return edit.map { Array(items[($0 + 1)...]) } ?? items
    }

    /// PASS has to answer every scenario of the plan by its id. The agent can fix this itself.
    static func uncovered(_ report: PipelineReport, scenarios: [PipelineReport.Scenario]) -> String? {
        guard report.verdict == .pass else { return nil }
        let missing = scenarios.filter { s in !report.checks.contains { $0.scenario == s.id } }
        guard !missing.isEmpty else { return nil }
        return "PASS needs a check for every scenario of the plan, with its id in the field \"scenario\". Missing: "
            + missing.map { "\($0.id) (\($0.title))" }.joined(separator: ", ") + ". If one could not be checked, use NOT_TESTED."
    }

    private func turnFinished(_ stage: UUID, run: UUID) {
        guard let (r, s) = live(run, stage), s.report == nil, let chat = tabs[stage]?.chat else { return }
        Task { await refreshGit(r) }
        guard !chat.budgetPaused else { return }
        if chat.hasRunningTasks {
            // The agent continues by itself when its background command ends. Don't wait for ever.
            let seen = chat.lastActivity
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(900))
                guard let self, let chat = self.tabs[stage]?.chat, !chat.busy, chat.lastActivity == seen else { return }
                self.turnEnded(stage, run: run, failure: nil)
            }
            return
        }
        var failure = chat.lastError
        if case .notice(_, let text, true)? = chat.items.last { failure = text }
        turnEnded(stage, run: run, failure: failure)
    }

    private func exited(_ stage: UUID, run: UUID) {
        guard !closing.contains(stage), let (_, s) = live(run, stage), s.report == nil else { return }
        turnEnded(stage, run: run, failure: tabs[stage]?.chat?.lastError ?? "The agent’s process ended before its report.")
    }

    private func turnEnded(_ stage: UUID, run: UUID, failure: String?) {
        enqueue(run) { [weak self] in
            guard let self, let (_, s) = self.live(run, stage), s.report == nil else { return }
            await self.end(stage, run: run, failure: failure)
        }
    }

    /// Closes the agent, looks at what it left behind and tells the engine.
    private func end(_ stageID: UUID, run id: UUID, failure: String? = nil) async {
        guard let (_, ending) = live(id, stageID) else { return }
        let items = tabs[stageID]?.chat?.items ?? []
        let ran = PipelineEvidenceCheck.commands(in: ending.step == .build ? Self.afterLastEdit(items) : items)
        let simulators = PipelineAgentRegistry.shared.simulators(seenBy: ending.token)
        guard await close(stageID) else {
            try? apply(.ended(stage: stageID, .init(failure: "The agent’s process could not be stopped, so its work can’t be checked.")), to: id)
            return
        }
        guard let (run, stage) = live(id, stageID) else { return }
        let folder = run.worktree
        let checks = stage.report?.checks ?? []
        let seen = await Task.detached(priority: .userInitiated) {
            (tree: try? PipelineSnapshot.tree(in: folder), git: try? PipelineSnapshot.gitState(in: folder), devices: PipelineEvidenceCheck.devices(for: checks, commands: ran, seen: simulators))
        }.value
        guard live(id, stageID) != nil, let r = runs.firstIndex(where: { $0.id == id }), let s = runs[r].stages.firstIndex(where: { $0.id == stageID }) else { return }
        if stage.step == .test || stage.step == .build {
            runs[r].stages[s].report?.confirm { PipelineEvidenceCheck.confirms($0, commands: ran, devices: seen.devices) }
        }
        var out = PipelineEvent.Observation(tree: seen.tree, git: seen.git, failure: failure)
        do {
            if let plan = stage.report?.planMarkdown { out.planFile = try store.writePlan(plan, run: id) }
            try apply(.ended(stage: stageID, out), to: id)
        } catch {
            errors[id] = error.localizedDescription
        }
        await refreshGit(run)
    }

    /// Ends the stage's process and its rights. False when the process would not go.
    private func close(_ stage: UUID) async -> Bool {
        closing.insert(stage)
        let gone = await tabs[stage].asyncMap { await self.stop($0) } ?? true
        for run in runs { if let s = run.stage(stage) { PipelineAgentRegistry.shared.revoke(s.token) } }
        return gone
    }

    private func stop(_ tab: ClaudeTab) async -> Bool {
        guard let chat = tab.chat else { return true }
        chat.locked = true
        guard chat.running else { return true }
        let pid = chat.pid
        let children = await Task.detached { PipelineProcess.descendants(of: pid) }.value
        chat.stop()
        for _ in 0..<50 where chat.running { try? await Task.sleep(for: .milliseconds(100)) }
        if chat.running, chat.pid == pid, pid > 0 { kill(pid, SIGKILL) }
        for _ in 0..<50 where chat.running { try? await Task.sleep(for: .milliseconds(100)) }
        await PipelineProcess.end(children)
        return !chat.running
    }

    private func checkCLI() async throws {
        guard !cliSupported else { return }
        guard let bin = ClaudeLauncher.claudeBinary else { throw PipelineError(message: "Claude Code isn’t installed. Install it, then try again.") }
        let version = await Task.detached { PipelineProcess.output(bin, ["--version"]) }.value
        guard PipelineRolePolicy.supports(cli: version) else {
            throw PipelineError(message: "Tasks need Claude Code \(PipelineRolePolicy.minimumCLI.map(String.init).joined(separator: ".")) or newer. Update it with “claude update”.")
        }
        cliSupported = true
    }

    // MARK: Tabs

    private func configDir(_ run: PipelineRun) -> String? {
        run.profileID == nil ? ClaudeProfiles.shared.activeOverride : ClaudeProfiles.shared.profile(id: run.profileID)?.configDir
    }

    private func title(_ stage: PipelineStage, _ run: PipelineRun) -> String { "\(stage.step.title) · \(run.title)" }

    /// The tab of a stage that already ran, opened asleep and read-only when it isn't open.
    @discardableResult
    private func ensureTab(for stage: PipelineStage, in run: PipelineRun) -> ClaudeTab? {
        guard let ws = workspace else { return nil }
        if let tab = tabs[stage.id], ws.tabs.contains(where: { $0 === tab }) { return tab }
        guard let session = stage.sessionID else { return nil }
        let tab = ws.tabs.first { $0.pipeline?.run == run.id && $0.sessionId == session } ?? {
            let tab = ws.pipelineTab(PipelineTabRef(run: run.id, step: stage.step), folder: run.worktree, title: title(stage, run), sessionId: session, configDir: configDir(run))
            tab.chat?.sessionId = session
            tab.chat?.locked = true
            tab.pendingHistory = SessionRewind.sessionFile(id: session, configDir: configDir(run))
            return tab
        }()
        // Rounds that continued one session share its chat.
        for s in run.stages where s.sessionID == session { tabs[s.id] = tab }
        return tab
    }

    private func launchTab(for stage: PipelineStage, in run: PipelineRun, session: String?) -> ClaudeTab? {
        let old = session.flatMap { sid in run.stages.last { $0.sessionID == sid } }.flatMap { ensureTab(for: $0, in: run) }
        guard let tab = old ?? workspace?.pipelineTab(PipelineTabRef(run: run.id, step: stage.step), folder: run.worktree, title: title(stage, run), sessionId: "", configDir: configDir(run)) else { return nil }
        tabs[stage.id] = tab
        if selectedRunID == run.id, selectedStageID == nil { workspace?.selectedTabID = tab.id }
        return tab
    }
}

private extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async -> T) async -> T? {
        guard let self else { return nil }
        return await f(self)
    }
}
