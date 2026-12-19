import SwiftUI

enum FixSource: Hashable {
    case reviewer, composed, ci
}

/// Where the fix prompt goes: a new agent session (folder, worktree, Open in, Mode) or a session
/// that already exists (an open agent tab, or a past session of this repo from history).
enum FixDestination: Hashable {
    case new, existing
}

enum FixSessionChoice: Hashable {
    case tab(UUID)
    case history(String)
}

struct FixWithClaudeSheet: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    var ci: CIFixRequest?
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @AppStorage("claudeTarget.v2") private var target: ClaudeTarget = .app
    @AppStorage("claudeMode") private var mode: ClaudePermissionMode = .standard
    @AppStorage("agentFix.isolatedWorktree") private var isolate = true
    @State private var worktreePath: String?
    @AppStorage("agentFix.profile") private var profileID = ""
    @State private var launching = false
    @State private var found: FoundFixPrompt?
    @State private var source: FixSource = .composed
    @State private var selected: Set<String> = []
    @State private var options = FixOptions()
    @State private var custom: String?
    @State private var folder: String?
    @State private var detecting = true
    @State private var error: String?
    @State private var ciItems: [String: CIFailure] = [:]
    @State private var ciSelected: Set<String> = []
    @State private var ciLoading = false
    @State private var ciGeneration = 0
    @State private var ciHead: String?
    @State private var ciNonce = CIFixPrompt.nonce()
    @State private var ciStale = false
    @State private var tickets: [JiraIssue] = []
    @State private var installing = false
    @State private var claudeInstalled = ClaudeLauncher.claudeBinary != nil
    @State private var destination: FixDestination = .new
    @State private var sessionChoice: FixSessionChoice?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var allFailing: [CheckContext] { CIFailureCollector.failing(pr.checks) }
    private var failing: [CheckContext] { CIFailureCollector.shown(allFailing, focus: ci?.focus) }
    private var ciKey: String { source == .ci ? pr.headRefOid + "|" + failing.map(\.id).joined(separator: ",") : "" }
    private var threads: [ReviewThread] { pr.reviewThreads.nodes.filter { !$0.isResolved } }
    private var general: [GeneralFeedback] { FixPrompt.generalFeedback(pr) }

    private var generated: String {
        if source == .reviewer, let found {
            return FixPromptExtractor.wrap(found, pr: pr, options: options)
        }
        if source == .ci {
            let chosen = failing.filter { ciSelected.contains($0.id) }
            return CIFixPrompt.build(pr: pr, repo: model.ref.repo, failures: chosen.compactMap { ciItems[$0.id] }, pending: chosen.filter { ciItems[$0.id] == nil }.map { CIFailure(check: $0).name }, options: options, nonce: ciNonce)
        }
        let chosen = threads.filter { selected.contains($0.id) }
        return FixPrompt.build(pr: pr, repo: model.ref.repo, threads: chosen, general: general, options: options, tickets: tickets)
    }

    private var prompt: String { custom ?? generated }

    var body: some View {
        ZStack {
            form
                .opacity(installing ? 0 : 1)
                .allowsHitTesting(!installing)
                .accessibilityHidden(installing)
            if installing {
                ClaudeInstallPane(onBack: { installing = false }, onInstalled: {
                    claudeInstalled = true
                    if !target.available { target = .app }
                    installing = false
                })
            }
        }
        .padding(20)
        .frame(width: 780, height: 680)
        .glassSheetBackground()
    }

    private var privacyLine: String {
        if destination == .existing { return "The prompt goes to the chosen agent session on this Mac. It keeps its own folder and mode. Nothing passes through PullYard." }
        if target == .copy { return "The prompt goes to your clipboard. Nothing passes through PullYard." }
        let raw = target == .app ? app.claude.mode.rawValue : mode.rawValue
        let approves = target != .desktop && (raw == "default" || raw == "plan")
        return "Runs on this Mac with your Claude account." + (approves ? " You approve each step." : "") + " Nothing passes through PullYard."
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(systemImage: "wrench.and.screwdriver", color: .syCoral, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Fix with agent").font(.syHeadline).foregroundStyle(Color.syText)
                    HStack(spacing: 6) {
                        Text(verbatim: "#\(pr.number)").foregroundStyle(Color.syDim).monospaced()
                        Text(pr.title).foregroundStyle(Color.syMuted).lineLimit(1)
                    }
                    .font(.syCallout)
                }
            }
            sourcePicker
            if source == .composed { composedOptions }
            if source == .ci { ciOptions }
            HStack(spacing: 16) {
                Toggle("Commit", isOn: $options.commit)
                Toggle("Push", isOn: $options.push)
                if source != .ci {
                    Toggle("Reply and resolve threads", isOn: $options.replyAndResolve)
                        .disabled(!options.push)
                }
            }
            .toggleStyle(.checkbox)
            .onChange(of: options.push) { _, push in if !push { options.replyAndResolve = false } }
            promptEditor
            destinationPicker
            if destination == .existing {
                sessionList
                if !claudeInstalled {
                    ClaudeMissingRow(install: { installing = true }, checked: { claudeInstalled = true })
                }
                if let error { Text(error).font(.syCaption).foregroundStyle(Color.syRed) }
                sendRow
            } else {
                ClaudeFolderRow(repo: model.ref.repo, folder: $folder, detecting: detecting, clone: CloneRoot.remote(fromPR: pr.url).map { CloneSource(remote: $0, isGitHub: model.provider.isGitHub) })
                if !claudeInstalled, target != .copy {
                    ClaudeMissingRow(install: { installing = true }, checked: {
                        claudeInstalled = true
                        if !target.available { target = .app }
                    })
                }
                ClaudeWorktreeRow(folder: folder, number: pr.number, target: target, isolate: $isolate, worktreePath: $worktreePath)
                if let error { Text(error).font(.syCaption).foregroundStyle(Color.syRed) }
                ClaudeLaunchRow(target: $target, mode: $mode, profileID: Binding(get: { ClaudeProfiles.shared.profile(id: profileID).map { p in ClaudeProfiles.shared.visible.contains(p) ? p.id : ClaudeProfiles.shared.activeID } ?? ClaudeProfiles.shared.activeID }, set: { profileID = $0 }), canLaunch: !launching && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (target == .copy || folder != nil) && !(source == .ci && (ciLoading || ciSelected.isEmpty)), onLaunch: launch)
            }
            Text(privacyLine)
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: source) { custom = nil }
        .onChange(of: custom == nil) { if custom == nil { ciStale = false } }
        .onChange(of: selected) { custom = nil }
        .onChange(of: ciSelected) { custom = nil }
        .onChange(of: options.commit) { custom = nil }
        .onChange(of: options.push) { custom = nil }
        .onChange(of: options.replyAndResolve) { custom = nil }
        .onChange(of: options.includeGeneral) { custom = nil }
        .task(id: ciKey) {
            guard source == .ci else { return }
            if ciHead != pr.headRefOid {
                ciHead = pr.headRefOid
                ciItems = [:]
            }
            let ids = Set(failing.map(\.id))
            ciSelected.formIntersection(ids)
            if ciSelected.isEmpty { ciSelected = ids }
            guard failing.contains(where: needsGather) else { return }
            await gatherCI()
        }
        .task {
            found = FixPromptExtractor.latest(in: pr)
            if let ci, !failing.isEmpty {
                source = .ci
                let focus = failing.filter { $0.id == ci.focus }.map(\.id)
                ciSelected = Set(focus.isEmpty ? failing.map(\.id) : focus)
            } else {
                source = found != nil ? .reviewer : .composed
                ciSelected = Set(failing.map(\.id))
            }
            selected = Set(threads.filter { !$0.isOutdated }.map(\.id))
            if selected.isEmpty { selected = Set(threads.map(\.id)) }
            folder = await LocalRepoStore.detect(model.ref.repo)
            detecting = false
        }
        .task(id: pr.url) {
            let store = JiraConnections.shared
            guard store.isConfigured else { return }
            var found: [JiraIssue] = []
            for key in JiraTab.keys(for: pr).prefix(3) {
                if let issue = try? await store.fetchIssue(key, repo: model.ref.repo) { found.append(issue) }
            }
            guard !found.isEmpty else { return }
            tickets = found
        }
    }

    @ViewBuilder
    private var sourcePicker: some View {
        if found != nil || !failing.isEmpty, PRGlass.isOn(reduceTransparency) {
            GlassSegmented(selection: $source, options: sourceOptions)
        } else if found != nil || !failing.isEmpty {
            Picker("", selection: $source) {
                if let found {
                    Text("Fix prompt by @\(found.author)" + (found.date.map { " · \(Fmt.rel($0))" } ?? "")).tag(FixSource.reviewer)
                }
                Text("Build from comments" + " (\(threads.count))").tag(FixSource.composed)
                if !failing.isEmpty {
                    Text("Failing checks (\(failing.count))").tag(FixSource.ci)
                }
            }
            .pickerStyle(.segmented).tint(Color.sySlateFill)
            .labelsHidden()
        } else {
            Label("No fix prompt on this pull request, so the prompt is built from unresolved comments", systemImage: "info.circle")
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
        }
    }

    private var sourceOptions: [(value: FixSource, title: String)] {
        var out: [(value: FixSource, title: String)] = []
        if let found { out.append((.reviewer, "Fix prompt by @\(found.author)" + (found.date.map { " · \(Fmt.rel($0))" } ?? ""))) }
        out.append((.composed, "Build from comments" + " (\(threads.count))"))
        if !failing.isEmpty { out.append((.ci, "Failing checks (\(failing.count))")) }
        return out
    }

    private var composedOptions: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Unresolved comments").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                Spacer()
                Button("All") { selected = Set(threads.map(\.id)) }.buttonStyle(.link).font(.syCaption)
                Button("None") { selected = [] }.buttonStyle(.link).font(.syCaption)
            }
            PYScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if threads.isEmpty {
                        Text("No unresolved comments").font(.syCallout).foregroundStyle(Color.syDim)
                    }
                    ForEach(threads) { th in
                        Toggle(isOn: Binding(get: { selected.contains(th.id) }, set: { on in if on { selected.insert(th.id) } else { selected.remove(th.id) } })) {
                            HStack(spacing: 6) {
                                Text("\(th.path)\((th.line ?? th.originalLine).map { ":\($0)" } ?? "")")
                                    .font(.syCaption.monospaced())
                                    .foregroundStyle(Color.sySky)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                if th.isOutdated { ChipView(text: "outdated", color: .syAmber) }
                                Text("@\(th.comments.nodes.first?.author?.login ?? "?"): \(th.comments.nodes.first?.body.replacingOccurrences(of: "\n", with: " ") ?? "")")
                                    .font(.syCaption)
                                    .foregroundStyle(Color.syMuted)
                                    .lineLimit(1)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                    if !general.isEmpty {
                        Toggle("General review feedback (\(general.count))", isOn: $options.includeGeneral)
                            .toggleStyle(.checkbox)
                            .font(.syCaption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(maxHeight: 130)
            .glassCardOr(radius: 8)
        }
    }

    private var ciOptions: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Failing checks").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                if allFailing.count > failing.count {
                    Text("showing \(failing.count) of \(allFailing.count)").font(.syCaption).foregroundStyle(Color.syDim)
                }
                if ciLoading {
                    PYLoader(size: 12)
                    Text("Collecting logs…").font(.syCaption).foregroundStyle(Color.syDim)
                }
                Spacer()
                Button("All") { ciSelected = Set(failing.map(\.id)) }.buttonStyle(.link).font(.syCaption)
                Button("None") { ciSelected = [] }.buttonStyle(.link).font(.syCaption)
            }
            PYScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(failing) { c in
                        Toggle(isOn: Binding(get: { ciSelected.contains(c.id) }, set: { on in if on { ciSelected.insert(c.id) } else { ciSelected.remove(c.id) } })) {
                            HStack(spacing: 6) {
                                OutcomeIcon(outcome: c.outcome)
                                Text(c.workflowName.map { "\($0) / \(c.title)" } ?? c.title)
                                    .font(.syCaption)
                                    .foregroundStyle(Color.syText)
                                    .lineLimit(1)
                                ciStatus(c)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(maxHeight: 130)
            .glassCardOr(radius: 8)
        }
    }

    @ViewBuilder
    private func ciStatus(_ c: CheckContext) -> some View {
        if let item = ciItems[c.id] {
            if let note = item.note {
                Label("partial", systemImage: "exclamationmark.triangle.fill")
                    .font(.syCaption)
                    .foregroundStyle(Color.syAmber)
                    .help(note)
            } else {
                Text(ciDetail(item)).font(.syCaption).foregroundStyle(Color.syDim).lineLimit(1)
            }
        } else if ciLoading {
            PYLoader(size: 12)
        }
    }

    private func ciDetail(_ item: CIFailure) -> String {
        var parts: [String] = []
        if let e = item.excerpt, !e.isEmpty { parts.append("log \(ByteCountFormatter.string(fromByteCount: Int64(e.utf8.count), countStyle: .file))") }
        if !item.annotations.isEmpty { parts.append(plural(item.annotations.count, "annotation", "annotations")) }
        if item.summary != nil, item.kind != .actions { parts.append("summary") }
        return parts.isEmpty ? "no details" : parts.joined(separator: " · ")
    }

    private func needsGather(_ c: CheckContext) -> Bool {
        guard let item = ciItems[c.id] else { return true }
        return item.note != nil
    }

    private func gatherCI() async {
        ciGeneration += 1
        let generation = ciGeneration
        ciLoading = true
        defer { if ciGeneration == generation { ciLoading = false } }
        guard let api = model.api else { return }
        let repo = model.ref.repo
        var queue = failing.filter(needsGather)[...]
        let seed = ci.flatMap { r in r.log.map { (r.focus, $0) } }
        await withTaskGroup(of: CIFailure.self) { group in
            func next() {
                guard let c = queue.popFirst() else { return }
                let log = seed?.0 == c.id ? seed?.1 : nil
                group.addTask { await CIFailureCollector.collect(api: api, repo: repo, check: c, log: log) }
            }
            for _ in 0..<CIFailureCollector.concurrency { next() }
            for await item in group {
                guard !Task.isCancelled, ciGeneration == generation else {
                    group.cancelAll()
                    return
                }
                ciItems[item.id] = item
                if custom != nil { ciStale = true }
                next()
            }
        }
    }

    // MARK: - Destination: new or existing session

    @ViewBuilder
    private var destinationPicker: some View {
        if PRGlass.isOn(reduceTransparency) {
            GlassSegmented(selection: $destination, options: [(FixDestination.new, "New session"), (FixDestination.existing, "Existing session")])
        } else {
            Picker("", selection: $destination) {
                Text("New session").tag(FixDestination.new)
                Text("Existing session").tag(FixDestination.existing)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }

    /// True when `path` is the PR's local clone, inside it (e.g. `.claude/worktrees/pr-N`) or a
    /// legacy sibling worktree folder. Without a detected clone: same folder name as the repo.
    private func inRepo(_ path: String) -> Bool {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let folder else { return (p as NSString).lastPathComponent.lowercased() == model.ref.repo.name.lowercased() }
        let f = URL(fileURLWithPath: folder).standardizedFileURL.path
        return p == f || p.hasPrefix(f + "/") || p.hasPrefix(f + "-worktrees/")
    }

    /// Open agent tabs, this repo's first (then most recently started).
    private var openTabs: [ClaudeTab] {
        app.claude.tabs.sorted { a, b in
            let ra = inRepo(a.folder), rb = inRepo(b.folder)
            if ra != rb { return ra }
            return a.startedAt > b.startedAt
        }
    }

    /// Past sessions of this repo that are not open in a tab, newest first.
    private var historySessions: [ClaudeSessionInfo] {
        let open = Set(app.claude.tabs.map(\.sessionId))
        return app.claude.projects
            .filter { inRepo($0.path) }
            .flatMap(\.sessions)
            .filter { !open.contains($0.id) && !$0.archived }
            .sorted { $0.modified > $1.modified }
            .prefix(10)
            .map { $0 }
    }

    private var sessionList: some View {
        let tabs = openTabs
        let history = historySessions
        return VStack(alignment: .leading, spacing: 4) {
            Text("Send to").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
            PYScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if tabs.isEmpty && history.isEmpty {
                        Text(app.claude.loadingProjects ? "Loading sessions…" : "No open agent sessions and no past sessions for this repository")
                            .font(.syCallout)
                            .foregroundStyle(Color.syDim)
                            .padding(6)
                    }
                    if !tabs.isEmpty {
                        sectionHeader("Open")
                        ForEach(tabs) { tab in
                            sessionRow(.tab(tab.id), title: tab.title, folder: tab.folder, detail: stateTitle(tab), dot: stateColor(tab), disabled: tab.chat == nil, disabledReason: "Terminal sessions can’t receive prompts from here")
                        }
                    }
                    if !history.isEmpty {
                        sectionHeader("Recent in \(model.ref.repo.name)")
                        ForEach(history) { s in
                            sessionRow(.history(s.id), title: AgentSessionPrefs.shared.title(s), folder: s.cwd, detail: Fmt.rel(s.modified), dot: .syDim, disabled: false, disabledReason: nil)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            .frame(height: 170)
            .glassCardOr(radius: 8)
        }
        .task { await app.claude.reloadProjects(force: false) }
        .onAppear(perform: preselectSession)
        .onChange(of: tabs.map(\.id)) { preselectSession() }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.syCaption2.weight(.semibold))
            .foregroundStyle(Color.syDim)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func sessionRow(_ choice: FixSessionChoice, title: String, folder: String, detail: String, dot: Color, disabled: Bool, disabledReason: String?) -> some View {
        let selected = sessionChoice == choice
        let glass = PRGlass.isOn(reduceTransparency)
        return Button {
            sessionChoice = choice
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

    /// Keeps a valid choice: the first chat tab of this repo, else the newest past session.
    private func preselectSession() {
        switch sessionChoice {
        case .tab(let id)? where app.claude.tabs.contains(where: { $0.id == id && $0.chat != nil }): return
        case .history(let id)? where historySessions.contains(where: { $0.id == id }): return
        default: break
        }
        if let tab = openTabs.first(where: { $0.chat != nil && inRepo($0.folder) }) {
            sessionChoice = .tab(tab.id)
        } else if let s = historySessions.first {
            sessionChoice = .history(s.id)
        } else {
            sessionChoice = openTabs.first(where: { $0.chat != nil }).map { .tab($0.id) }
        }
    }

    private var canSend: Bool {
        sessionChoice != nil && claudeInstalled && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !(source == .ci && (ciLoading || ciSelected.isEmpty))
    }

    private var sendRow: some View {
        HStack(spacing: 10) {
            Spacer()
            Button("Cancel") { dismiss() }
                .prGlassSecondary()
                .keyboardShortcut(.cancelAction)
            Button("Send to session", action: sendToSession)
                .prGlassPrimary(.syCoralFill)
                .buttonStyle(.borderedProminent)
                .tint(Color.syCoralFill)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
        }
    }

    /// Sends the prompt to the chosen session: selects the open tab (or reopens the past
    /// session), shows Agents, wakes the agent if asleep and sends; a busy agent queues it.
    private func sendToSession() {
        let ws = app.claude
        var tab: ClaudeTab?
        switch sessionChoice {
        case .tab(let id)?:
            tab = ws.tabs.first { $0.id == id }
        case .history(let id)?:
            if let s = historySessions.first(where: { $0.id == id }) { tab = ws.resume(s, kind: .chat) }
        case nil:
            break
        }
        guard let tab, tab.chat != nil else {
            error = "That session can’t receive prompts. Pick a chat session."
            return
        }
        ws.selectedTabID = tab.id
        app.section = .claude
        ws.send(prompt, to: tab)
        let launch = CIFixLaunch(tabID: tab.id, target: .app, headOid: pr.headRefOid, at: Date())
        if source == .ci { ws.ciFixes[model.ref] = launch }
        ws.prFixes[model.ref] = launch
        if source != .ci {
            let ids = (source == .composed ? threads.filter { selected.contains($0.id) } : threads).map(\.id)
            if !ids.isEmpty { ws.reviewFixes[model.ref] = ReviewFixLaunch(threadIDs: ids, headOid: pr.headRefOid, at: Date()) }
        }
        dismiss()
    }

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Prompt").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                if custom != nil {
                    ChipView(text: "edited", color: .syAmber)
                    Button("Reset") { custom = nil }.buttonStyle(.link).font(.syCaption)
                }
                if source == .ci, custom != nil, ciStale || ciLoading {
                    Label(ciLoading ? "Logs still loading — your edit won’t include them" : "Logs loaded after your edit — Reset to include them", systemImage: "exclamationmark.triangle.fill")
                        .font(.syCaption)
                        .foregroundStyle(Color.syAmber)
                }
                Spacer()
                Text("\(prompt.count)").font(.syCaption2.monospacedDigit()).foregroundStyle(Color.syDim)
            }
            TextEditor(text: Binding(get: { prompt }, set: { custom = $0 }))
                .font(.sy(size: 11.5, design: .monospaced))
                .foregroundStyle(Color.syText)
                .scrollContentBackground(.hidden)
                .padding(8)
                .glassCardOr(radius: 10, fill: .sySunken)
        }
    }

    private func launch() {
        let name = source == .ci ? "Fix CI PR #\(pr.number): \(pr.title)" : "Fix PR #\(pr.number): \(pr.title)"
        launching = true
        error = nil
        Task {
            defer { launching = false }
            do {
                let tab = try await ClaudeLauncher.startForPR(app: app, prompt: prompt, folder: folder, isolate: isolate, worktreePath: worktreePath, pr: pr, repo: model.ref.repo, target: target, mode: mode, name: name, profileID: ClaudeProfiles.shared.profile(id: profileID).flatMap { ClaudeProfiles.shared.visible.contains($0) ? $0.id : nil })
                if source == .ci, target != .copy {
                    app.claude.ciFixes[model.ref] = CIFixLaunch(tabID: tab?.id, target: target, headOid: pr.headRefOid, at: Date())
                }
                if let tab {
                    app.claude.prFixes[model.ref] = CIFixLaunch(tabID: tab.id, target: target, headOid: pr.headRefOid, at: Date())
                }
                if source != .ci, target != .copy {
                    let ids = (source == .composed ? threads.filter { selected.contains($0.id) } : threads).map(\.id)
                    if !ids.isEmpty { app.claude.reviewFixes[model.ref] = ReviewFixLaunch(threadIDs: ids, headOid: pr.headRefOid, at: Date()) }
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct ClaudeFixBanner: View {
    let pr: PullRequestDetail
    let action: () -> Void

    var body: some View {
        let open = pr.reviewThreads.nodes.filter { !$0.isResolved }
        let unresolved = open.filter { !$0.isOutdated }.count
        let outdated = open.count - unresolved
        let lastCommit = pr.lastCommit.nodes.first?.commit.committedDate
        let found = FixPromptExtractor.latest(in: pr).flatMap { f -> FoundFixPrompt? in
            guard let d = f.date, let lastCommit, lastCommit > d else { return f }
            return unresolved > 0 ? f : nil
        }
        if pr.isOpen, unresolved > 0 || found != nil {
            HStack(spacing: 8) {
                PRBannerGlyph(systemImage: "wrench.and.screwdriver", color: .syCoral)
                if unresolved > 0 {
                    Text(plural(unresolved, "unresolved comment", "unresolved comments"))
                        .foregroundStyle(Color.syText)
                }
                if outdated > 0 {
                    Text("· \(outdated) outdated").foregroundStyle(Color.syDim)
                        .help("Code these comments point to has changed since they were written")
                }
                if let found {
                    if unresolved > 0 { Text("·").foregroundStyle(Color.syDim) }
                    Text("Fix prompt by @\(found.author)" + (found.date.map { " · \(Fmt.rel($0))" } ?? ""))
                        .foregroundStyle(Color.syMuted)
                }
                Spacer()
                Button("Fix with agent", action: action)
                    .prGlassPrimary(.syCoralFill)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.syCoralFill)
            }
            .font(.syCallout)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .prGlassBanner(.syCoral, classic: 0.08)
            .padding(.horizontal, 16)
            .padding(.top, 6)
        }
    }
}

struct ReReviewBanner: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    var inset = true
    let more: () -> Void
    @State private var sending = false
    @State private var requested: [String]?

    var body: some View {
        let stale = model.staleReviews
        let logins = stale.map(\.login)
        let canAct = pr.isOpen && (pr.viewerDidAuthor || pr.viewerCanUpdate)
        Group {
            if let requested {
                banner {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.syGreen)
                    Text("Requested").fontWeight(.semibold).foregroundStyle(Color.syText)
                    Text("· Review re-requested from " + mentions(requested))
                        .foregroundStyle(Color.syMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                }
                .transition(.opacity)
            } else if canAct, !logins.isEmpty {
                banner {
                    PRBannerGlyph(systemImage: "arrow.triangle.2.circlepath", color: .sySky)
                    Text(message(stale))
                        .foregroundStyle(Color.syText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let d = model.lastCommitDate {
                        Text("· \(Fmt.rel(d))").foregroundStyle(Color.syMuted).lineLimit(1)
                    }
                    Spacer()
                    Button("Other…", action: more)
                        .prGlassSecondary()
                        .controlSize(.small)
                    Button {
                        send(logins)
                    } label: {
                        HStack(spacing: 5) {
                            if sending {
                                PYLoader(size: 12)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(logins.count == 1 ? "Re-request review" : "Re-request review (\(logins.count))")
                        }
                    }
                    .prGlassPrimary(.sySky)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.sySky)
                    .disabled(sending || model.busy)
                }
                .transition(.opacity)
            }
        }
        .animation(Motion.smooth, value: requested)
        .animation(Motion.smooth, value: logins)
    }

    private func banner<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .font(.syCallout)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .prGlassBanner(.sySky, classic: 0.08)
            .padding(.horizontal, inset ? 16 : 0)
            .padding(.top, inset ? 6 : 0)
    }

    private func mentions(_ logins: [String]) -> String {
        logins.map { "@\($0)" }.joined(separator: ", ")
    }

    private func message(_ stale: [(login: String, commits: Int?)]) -> String {
        let who = stale.count == 1 ? "@\(stale[0].login)" : stale.dropLast().map { "@\($0.login)" }.joined(separator: ", ") + " and @\(stale.last!.login)"
        let counts = stale.compactMap(\.commits)
        let what: String
        if counts.count == stale.count, let n = counts.max() {
            what = plural(n, "commit", "commits")
        } else {
            what = "new commits"
        }
        return pr.viewerDidAuthor ? "You pushed \(what) after \(who) reviewed" : "\(what.prefix(1).uppercased() + what.dropFirst()) pushed after \(who) reviewed"
    }

    private func send(_ logins: [String]) {
        sending = true
        Task {
            let ok = await model.requestReviewers(logins)
            sending = false
            guard ok else { return }
            requested = logins
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            requested = nil
        }
    }
}
