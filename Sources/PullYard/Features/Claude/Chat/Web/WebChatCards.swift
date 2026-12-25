import AppKit
import SwiftUI

/// Tabs whose error banner is waiting for a Terminal sign-in (the native banner's `@State waiting`).
/// Observable so the footer serializer re-runs when sign-in finishes.
@MainActor @Observable
final class WebChatSignInState {
    static let shared = WebChatSignInState()
    var waiting: Set<UUID> = []
}

/// Notices, the agent turn mark, and the footer: created PR card, working indicator,
/// budget-paused banner, error banner, welcome screen. Also the permission / question card
/// that the tools module embeds inside a tool card.
enum WebChatCards: WebChatModule {
    @MainActor static func serializeNotice(id: String, text: String, isError: Bool, ctx: WebChatContext) -> [String: Any] {
        ["text": text, "error": isError, "interrupted": text == "Interrupted"]
    }

    /// Footer entries after the transcript: (id, kind, data). Ids must not collide with item ids.
    @MainActor static func footer(ctx: WebChatContext) -> [(String, String, [String: Any])] {
        let chat = ctx.chat
        var out: [(String, String, [String: Any])] = []
        if chat.items.isEmpty {
            out.append(("#welcome", "welcome", welcome(ctx: ctx)))
        }
        if let url = chat.createdPR {
            let info = AgentShip.describe(url)
            out.append(("#created-pr", "created-pr", ["url": url, "title": info.title, "repo": info.repo]))
        }
        if chat.busy {
            var d: [String: Any] = ["text": chat.status ?? (chat.pendingCount > 0 ? "Waiting for you" : "Working…")]
            if let start = chat.turnStartedAt { d["start"] = start.timeIntervalSince1970 * 1000 }
            out.append(("#working", "working", d))
        }
        if chat.budgetPaused {
            out.append(("#budget", "budget", [
                "title": "Session cost \(SessionCost.format(chat.totalCost)) reached your \(SessionCost.format(SessionCost.budget)) limit",
                "button": "Continue (+\(SessionCost.format(SessionCost.budget)))",
            ]))
        }
        if let e = chat.lastError {
            out.append(("#error", "error", [
                "text": e,
                "auth": ChatSession.isAuthError(e),
                "waiting": WebChatSignInState.shared.waiting.contains(ctx.tab.id),
            ]))
        }
        return out
    }

    // MARK: Welcome (mirrors ChatWelcome's private suggestions / recent)

    @MainActor private static func recentSessions(ctx: WebChatContext) -> [ClaudeSessionInfo] {
        let root = ClaudeSessionParser.projectRoot(for: ctx.folder)
        let sid = ctx.chat.sessionId ?? ""
        return ctx.app.claude.projects.first { $0.path == root }?.sessions
            .filter { $0.id != sid && !AgentSessionPrefs.shared.isArchived($0) }.prefix(3).map { $0 } ?? []
    }

    @MainActor private static func welcome(ctx: WebChatContext) -> [String: Any] {
        let tab = ctx.tab
        let git = tab.git
        var suggestions: [[String: Any]] = []
        func add(_ icon: String, _ title: String, _ prompt: String) {
            suggestions.append(["icon": icon, "title": title, "prompt": prompt])
        }
        if !git.changes.isEmpty {
            add("eye", "Review my uncommitted changes", "Review my uncommitted changes (git diff HEAD). Point out bugs, risky parts and missing tests.")
            if let branch = git.branch, branch != "HEAD", let remote = git.remote {
                add("arrow.triangle.pull", "Open a \(remote.noun)", AgentShip.openPRPrompt(branch: branch, defaultBranch: nil, hasChanges: true, ahead: git.ahead, remote: remote))
            }
        }
        if let pr = ctx.app.claude.pullRequest(for: tab) {
            add("text.bubble", "Address review on #\(pr.number)", "Read the review comments on pull request #\(pr.number) (\(pr.url)) with gh, fix what is valid and reply to what is not.")
        }
        add("map", "Explain the project structure", "Explain the project structure: main modules, how they connect, and where to start reading.")
        add("ladybug", "Find bugs in recent changes", "Look at the last few commits and find likely bugs or regressions.")
        add("checkmark.seal", "Write tests for changed code", "Write tests for the code changed on this branch, following the existing test style.")

        var d: [String: Any] = [
            "key": "chat-welcome-\(ctx.folder)",
            "name": (ProjectRoot.of(ctx.folder) as NSString).lastPathComponent,
            "folder": ctx.folder,
            "brand": Theme.isBrand,
            "suggestions": Array(suggestions.prefix(4)),
            "recent": recentSessions(ctx: ctx).map { ["id": $0.id, "title": AgentSessionPrefs.shared.title($0), "rel": Fmt.rel($0.modified)] },
        ]
        if let branch = git.branch {
            d["branch"] = branch
            d["changes"] = git.changes.count
            d["ahead"] = git.ahead
        }
        return d
    }

    // MARK: Permission

    /// The permission / question card shown inside a tool card (`ToolCallView` → `PermissionCard`).
    /// `WebChatTools` embeds this under `"permission"` and renders it with `py.renderPermission`.
    @MainActor static func serializePermission(_ request: PermissionRequest, call: ChatToolCall, ctx: WebChatContext) -> [String: Any] {
        var d: [String: Any] = [
            "id": request.id,
            "tool": request.toolName,
            "resolved": request.resolved,
            // ⌘↩ allows only the oldest unresolved request (native `keyboardShortcut` condition).
            "first": ctx.chat.pendingPermissions.first(where: { !$0.resolved })?.id == request.id,
        ]
        switch request.toolName {
        case "AskUserQuestion":
            let questions = request.input["questions"] as? [[String: Any]] ?? []
            d["questions"] = questions.map { q -> [String: Any] in
                let options = q["options"] as? [[String: Any]] ?? []
                return [
                    "q": q["question"] as? String ?? "",
                    "multi": q["multiSelect"] as? Bool == true,
                    "options": options.map { o -> [String: Any] in
                        var out: [String: Any] = ["label": o["label"] as? String ?? ""]
                        if let desc = o["description"] as? String { out["desc"] = desc }
                        return out
                    },
                    // `compactMap` like the native `labels` (options without a label don't count).
                    "labels": options.compactMap { $0["label"] as? String },
                ]
            }
        case "ExitPlanMode":
            break
        default:
            let question: String = switch request.toolName {
            case "Bash": "Claude wants to run a command"
            case "Edit", "MultiEdit": "Claude wants to edit a file"
            case "Write": "Claude wants to write a file"
            case "WebFetch": "Claude wants to fetch a URL"
            default: "Claude wants to use \(request.toolName)"
            }
            d["question"] = question
            if let desc = request.description, !desc.isEmpty { d["description"] = desc }
            if let command = request.input["command"] as? String, !command.isEmpty { d["command"] = command }
            if let path = request.blockedPath ?? (request.input["file_path"] as? String) {
                d["path"] = ToolPresentation.relative(path, ctx.folder)
            }
            d["suggestions"] = request.suggestions.map(\.label)
        }
        return d
    }

    @MainActor private static func findRequest(_ payload: [String: Any], chat: ChatSession) -> PermissionRequest? {
        guard let id = payload["id"] as? String else { return nil }
        if let p = chat.pendingPermissions.first(where: { $0.id == id }) { return p }
        func search(_ calls: [ChatToolCall]) -> PermissionRequest? {
            for c in calls {
                if let p = c.permission, p.id == id { return p }
                if let p = search(c.children) { return p }
            }
            return nil
        }
        return search(chat.items.compactMap { item -> ChatToolCall? in if case .tool(let c) = item { return c } else { return nil } })
    }

    // MARK: Actions

    @MainActor static func handle(_ action: String, payload: [String: Any], ctx: WebChatContext) {
        let chat = ctx.chat
        switch action {
        // Permission card
        case "allow":
            guard let req = findRequest(payload, chat: chat) else { return }
            if let i = payload["always"] as? Int, req.suggestions.indices.contains(i) {
                chat.respond(req, allow: true, always: req.suggestions[i])
            } else {
                chat.respond(req, allow: true)
            }
        case "allowPlan":
            guard let req = findRequest(payload, chat: chat), let mode = payload["mode"] as? String else { return }
            chat.respond(req, allow: true)
            chat.setPermissionMode(mode)
        case "deny":
            guard let req = findRequest(payload, chat: chat) else { return }
            chat.respond(req, allow: false, message: payload["message"] as? String ?? "")
        case "submit":
            guard let req = findRequest(payload, chat: chat) else { return }
            var input = req.input
            input["answers"] = payload["answers"] as? [String: String] ?? [:]
            chat.respond(req, allow: true, updatedInput: input)
        case "skip":
            guard let req = findRequest(payload, chat: chat) else { return }
            chat.respond(req, allow: false, message: "The user skipped the question")
        // Footer
        case "stop":
            chat.interrupt()
        case "continueBudget":
            chat.continuePastBudget()
        case "restart":
            ctx.app.claude.restart(ctx.tab)
        case "reconnect":
            ctx.app.claude.reconnect(ctx.tab)
        case "signIn":
            let tab = ctx.tab
            let app = ctx.app
            WebChatSignInState.shared.waiting.insert(tab.id)
            ClaudeAccountStore.shared.reauthenticate {
                WebChatSignInState.shared.waiting.remove(tab.id)
                app.claude.reconnect(tab)
            }
        case "copyPR":
            guard let url = payload["url"] as? String else { return }
            copyToPasteboard(url, announce: false)
        case "openPR":
            guard let url = payload["url"] as? String else { return }
            if let r = GitHubURL.parse(url, allowShort: false) {
                ctx.app.section = .prs(.mine)
                ctx.app.open(r)
            } else if let u = URL(string: url) {
                LinkBrowser.open(u)
            }
        // Welcome
        case "suggest":
            guard let prompt = payload["prompt"] as? String else { return }
            chat.send(prompt)
        case "resume":
            guard let id = payload["id"] as? String,
                  let s = recentSessions(ctx: ctx).first(where: { $0.id == id }) else { return }
            _ = ctx.app.claude.resume(s)
        default:
            break
        }
    }

    // MARK: CSS

    static let css = #"""
    /* ---------- shared controls (macOS push buttons / rounded text fields) ---------- */
    .pb { -webkit-appearance: none; appearance: none; border: 0; margin: 0; display: inline-flex; align-items: center; justify-content: center;
      gap: 6px; white-space: nowrap; flex: none; min-width: 0; max-width: 100%; -webkit-user-select: none; user-select: none; cursor: default;
      font-size: 13px; line-height: 1; height: 21px; padding: 0 9px;
      border-radius: 6px; color: var(--sy-text); background: color-mix(in srgb, var(--sy-text) 12%, transparent);
      box-shadow: inset 0 0 0 .5px color-mix(in srgb, var(--sy-text) 8%, transparent);
      transition: background-color .12s ease-out, filter .12s ease-out, opacity .12s ease-out; }
    .pb:hover { background: color-mix(in srgb, var(--sy-text) 11%, transparent); }
    .pb:active { background: color-mix(in srgb, var(--sy-text) 17%, transparent); }
    .pb > .t { overflow: hidden; text-overflow: ellipsis; }
    .pb.sm { font-size: 11px; height: 18px; padding: 0 7px; gap: 5px; border-radius: 5px; }
    .pb.pro { background: var(--tint, var(--sy-accent)); color: #fff; box-shadow: none; }
    .pb.pro:hover { filter: brightness(1.07); }
    .pb.pro:active { filter: brightness(.88); }
    .pb:disabled { opacity: .45; pointer-events: none; }
    .pb.pro:disabled { background: color-mix(in srgb, var(--sy-text) 12%, transparent); color: var(--sy-text); }
    .pb:focus { outline: none; }
    .pb:focus-visible { box-shadow: 0 0 0 3px color-mix(in srgb, var(--sy-control-accent) 45%, transparent); }
    .pf { -webkit-appearance: none; appearance: none; flex: 1 1 auto; min-width: 0; box-sizing: border-box; margin: 0;
      height: 20px; padding: 0 8px; font: inherit; font-size: 13px; color: var(--sy-text);
      background: color-mix(in srgb, var(--sy-text) 7%, transparent); border: 0; border-radius: 5px; outline: none;
      transition: box-shadow .15s ease-out, background-color .15s ease-out; -webkit-user-select: text; user-select: text; cursor: text; }
    .pf::placeholder { color: color-mix(in srgb, var(--sy-text) 35%, transparent); }
    .pf:focus { box-shadow: 0 0 0 3px color-mix(in srgb, var(--sy-control-accent) 40%, transparent); }
    .pc-row { display: flex; align-items: center; gap: 8px; min-width: 0; }
    .pc-row.wrap { flex-wrap: wrap; }
    .pc-sp { flex: 1 1 0; min-width: 0; }
    .sfg { display: inline-block; flex: none; vertical-align: -0.15em;
      -webkit-mask: var(--sf) center / contain no-repeat; mask: var(--sf) center / contain no-repeat; background: currentColor; }

    /* ---------- notice ---------- */
    .nt { display: flex; align-items: center; gap: 6px; font-size: var(--fs-caption); color: var(--sy-muted); }
    .nt .ln { flex: 1 1 0; min-width: 0; height: 1px; background: var(--sy-line); }
    .nt .tx { flex: 0 1 auto; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .nt.err .tx { color: var(--sy-red); }
    .nt-int { display: flex; justify-content: flex-end; }
    .nt-int > span { display: inline-flex; align-items: center; gap: 5px; font-size: var(--fs-caption); color: var(--sy-muted);
      padding: 3px 9px; border-radius: 999px; background: color-mix(in srgb, var(--sy-text) 6%, transparent); }

    /* ---------- agent turn mark ---------- */
    .e.start:first-child { margin-top: 28px; }
    .turn-mark { position: absolute; left: 0; top: -28px; display: flex; align-items: center; gap: 6px; padding-bottom: 2px;
      pointer-events: none; -webkit-user-select: none; user-select: none; }
    .turn-mark .lbl { font-size: calc(11px * var(--zoom)); font-weight: 600; color: var(--sy-muted); line-height: 1.2; }

    /* ---------- logo ---------- */
    .pylogo { display: block; flex: none; overflow: visible; }

    /* ---------- permission card ---------- */
    .perm { display: flex; flex-direction: column; gap: 10px; padding: 14px; box-sizing: border-box; width: 100%;
      background: var(--sy-raised); border-radius: 12px;
      box-shadow: inset 0 0 0 1.5px color-mix(in srgb, var(--sy-amber) 55%, transparent),
                  0 3px 24px color-mix(in srgb, var(--sy-amber) 18%, transparent); }
    .perm .hd { display: flex; align-items: center; gap: 10px; min-width: 0; }
    .perm .hd .ic { width: 28px; height: 28px; border-radius: 50%; flex: none; display: flex; align-items: center; justify-content: center;
      color: var(--sy-amber-ink); background: color-mix(in srgb, var(--sy-amber) 18%, transparent); }
    .perm .hd .tt { display: flex; flex-direction: column; gap: 2px; min-width: 0; }
    .perm .q { font-size: var(--fs-callout); font-weight: 600; color: var(--sy-text); }
    .perm .ds { font-size: var(--fs-caption); color: var(--sy-muted); display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 3; overflow: hidden; }
    .perm .cmd { overflow-x: auto; overflow-y: hidden; scrollbar-width: none; background: var(--sy-sunken); border-radius: 8px;
      box-shadow: inset 0 0 0 1px var(--sy-line); }
    .perm .cmd::-webkit-scrollbar { display: none; }
    .perm .cmd pre { margin: 0; padding: 10px; font-family: var(--mono); font-size: calc(12px * var(--zoom)); line-height: 1.35;
      color: var(--sy-text); white-space: pre; width: max-content; -webkit-user-select: text; user-select: text; }
    .perm .path { display: flex; align-items: center; gap: 6px; min-width: 0; font-family: var(--mono); font-size: var(--fs-caption); color: var(--sy-muted); }
    .perm .path .tx { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; min-width: 0; direction: rtl; text-align: left; }
    .perm .kbd { font-family: var(--mono); font-size: var(--fs-caption); opacity: .75; }
    .perm .qs { display: flex; flex-direction: column; gap: 6px; }
    .perm .opt { -webkit-appearance: none; appearance: none; border: 0; background: none; padding: 0; margin: 0; width: 100%; text-align: left;
      display: flex; align-items: flex-start; gap: 8px; cursor: default; color: var(--sy-text); font: inherit; -webkit-user-select: none; user-select: none; }
    .perm .opt:active { opacity: .7; }
    .perm .opt:focus { outline: none; }
    .perm .opt:focus-visible { outline: 2px solid color-mix(in srgb, var(--sy-control-accent) 55%, transparent); outline-offset: 2px; border-radius: 4px; }
    .perm .opt .mk { color: var(--sy-dim); display: inline-flex; align-items: center; height: 1.45em; flex: none; }
    .perm .opt.on .mk { color: var(--sy-accent); }
    .perm .opt .bd { display: flex; flex-direction: column; gap: 1px; min-width: 0; }
    .perm .opt .od { font-size: var(--fs-caption); color: var(--sy-muted); }

    /* ---------- loaders ---------- */
    .pyl path { fill: none; stroke-linecap: round; }
    .pyl .v { stroke: var(--sy-violet); } .pyl .a { stroke: var(--sy-accent); }
    .pyl.anim .n { animation: pyl-node 1.8s ease-in-out infinite, pyl-vn 1.8s step-end infinite; }
    .pyl.anim .c { animation: pyl-curve 1.8s ease-in-out infinite, pyl-vc 1.8s step-end infinite; }
    @keyframes pyl-node { 0% { stroke-dasharray: 0 2; stroke-dashoffset: 0; } 25% { stroke-dasharray: 1 2; stroke-dashoffset: 0; }
      50% { stroke-dasharray: 1 2; stroke-dashoffset: 0; } 100% { stroke-dasharray: 0 2; stroke-dashoffset: -1; } }
    @keyframes pyl-curve { 0% { stroke-dasharray: 0 2; stroke-dashoffset: 0; } 12% { stroke-dasharray: 0 2; stroke-dashoffset: 0; }
      50% { stroke-dasharray: 1 2; stroke-dashoffset: 0; } 100% { stroke-dasharray: 0 2; stroke-dashoffset: -1; } }
    @keyframes pyl-vn { 0% { opacity: 0; } 0.5% { opacity: 1; } 99.5% { opacity: 0; } }
    @keyframes pyl-vc { 0% { opacity: 0; } 12.5% { opacity: 1; } 99.5% { opacity: 0; } }
    .wake { display: inline-block; flex: none; width: 20px; height: 12px; overflow: visible; }
    .wake path { fill: none; stroke-width: 2; stroke-linecap: round; opacity: .8; }
    .wake.anim path { opacity: .45; animation: wake .625s ease-in-out infinite; }
    @keyframes wake { 0%, 100% { transform: translateY(0); opacity: .45; } 50% { transform: translateY(-3.4px); opacity: 1; } }

    /* ---------- working indicator ---------- */
    .wk { display: flex; align-items: center; gap: 10px; font-size: var(--fs-callout); }
    .wk .pill { display: inline-flex; align-items: center; gap: 8px; height: 32px; box-sizing: border-box; padding: 0 14px 0 10px; min-width: 0;
      border-radius: 999px; background: color-mix(in srgb, var(--sy-agent-accent) 8%, transparent);
      box-shadow: inset 0 0 0 1px color-mix(in srgb, var(--sy-agent-accent) 20%, transparent); }
    .wk .ld { width: 18px; height: 18px; display: flex; align-items: center; justify-content: center; flex: none; }
    .wk .tx { color: var(--sy-text); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; min-width: 0; }
    .wk .el { font-size: var(--fs-caption); color: var(--sy-muted); font-variant-numeric: tabular-nums; flex: none; }
    .wk .el:empty { display: none; }
    .wk .tx.rise { animation: wk-rise var(--py-dur-base) var(--py-ease); }
    .reduced .wk .tx.rise { animation: wk-fade var(--py-dur-fast) ease-out; }
    @keyframes wk-rise { from { opacity: 0; transform: translateY(6px); } to { opacity: 1; transform: none; } }
    @keyframes wk-fade { from { opacity: 0; } to { opacity: 1; } }

    /* ---------- created PR ---------- */
    .cpr { display: flex; align-items: center; gap: 12px; padding: 12px; border-radius: 10px;
      background: color-mix(in srgb, var(--sy-violet) 8%, transparent); box-shadow: inset 0 0 0 1px color-mix(in srgb, var(--sy-violet) 25%, transparent); }
    .cpr .tile { width: 30px; height: 30px; border-radius: 8.4px; flex: none; display: flex; align-items: center; justify-content: center;
      color: var(--sy-violet); background: color-mix(in srgb, var(--sy-violet) 14%, transparent); }
    .cpr .tt { display: flex; flex-direction: column; gap: 2px; min-width: 0; flex: 1 1 auto; margin-right: -4px; }
    .cpr .tt b { font-weight: 600; color: var(--sy-text); }
    .cpr .tt span { font-size: var(--fs-caption); color: var(--sy-muted); }
    .cpr .bt { display: flex; gap: 8px; flex: none; margin-left: 8px; }

    /* ---------- budget ---------- */
    .bud { display: flex; align-items: center; gap: 10px; padding: 10px; border-radius: 10px; background: color-mix(in srgb, var(--sy-amber) 10%, transparent); }
    .bud > .ic { color: var(--sy-amber); flex: none; display: inline-flex; }
    .bud .tt { display: flex; flex-direction: column; gap: 2px; min-width: 0; flex: 1 1 auto; }
    .bud .tt b { font-size: var(--fs-callout); font-weight: 500; color: var(--sy-text); }
    .bud .tt span { font-size: var(--fs-caption); color: var(--sy-muted); }

    /* ---------- error banner ---------- */
    .eb { display: flex; flex-direction: column; gap: 8px; padding: 12px 12px 12px 15px; border-radius: 8px; overflow: hidden; position: relative;
      background: var(--sy-raised); }
    .eb::before { content: ''; position: absolute; left: 0; top: 0; bottom: 0; width: 3px; background: var(--sy-amber); }
    .eb .lb { display: flex; align-items: flex-start; gap: 6px; color: var(--sy-amber); }
    .eb .lb .sfg { margin-top: .2em; }
    .eb .lb.head { font-weight: 600; }
    .eb .msg { font-size: var(--fs-callout); color: var(--sy-muted); }
    .eb .raw { font-size: var(--fs-caption); color: var(--sy-dim); display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 3; overflow: hidden; }

    /* ---------- welcome ---------- */
    .wl { position: relative; display: flex; flex-direction: column; gap: 20px; padding: 24px; border-radius: 16px; overflow: hidden;
      background: var(--sy-raised); box-shadow: inset 0 0 0 1px var(--sy-line); }
    .wl.brand { background: var(--sy-raised); }
    .wl .hd { display: flex; align-items: center; gap: 16px; min-width: 0; }
    .wl .hd .tt { display: flex; flex-direction: column; gap: 6px; min-width: 0; }
    .wl .name { font-family: "New York", ui-serif, Georgia, serif; font-weight: 600; font-size: calc(24px * var(--zoom)); line-height: 1.2; color: var(--sy-text); }
    .wl .chips { display: flex; gap: 6px; min-width: 0; }
    .wl .folder { font-size: var(--fs-caption); color: var(--sy-muted); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; direction: rtl; text-align: left; }
    .wl .tag { font-size: var(--fs-callout); color: var(--sy-muted); }
    .chip { display: inline-flex; align-items: center; gap: 3px; flex: none; height: calc(18px * var(--zoom)); padding: 0 6px; border-radius: 999px;
      font-size: calc(11px * var(--zoom)); font-weight: 600; white-space: nowrap; font-variant-numeric: tabular-nums; color: var(--c);
      background: color-mix(in srgb, var(--c) 12%, transparent); }
    @media (prefers-color-scheme: dark) { .chip { background: color-mix(in srgb, var(--c) 18%, transparent); } }
    .chip:hover { background: color-mix(in srgb, var(--c) 20%, transparent); }
    .wl .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
    .sug { -webkit-appearance: none; appearance: none; border: 0; margin: 0; font: inherit; font-size: var(--fs-callout); color: var(--sy-text);
      display: flex; align-items: center; gap: 10px; min-height: 48px; box-sizing: border-box; padding: 10px 12px; text-align: left; cursor: default;
      border-radius: 12px; background: color-mix(in srgb, var(--sy-panel) 80%, transparent);
      box-shadow: inset 0 0 0 1px var(--sy-line), 0 3px 16px rgba(0,0,0,0);
      transition: background-color .2s ease-out, box-shadow .2s ease-out, transform .22s var(--py-ease); -webkit-user-select: none; user-select: none; }
    .sug:hover { background: var(--sy-panel); box-shadow: inset 0 0 0 1px var(--sy-line-strong), 0 3px 16px rgba(0,0,0,0); }
    .sug:active { transform: scale(.98); }
    .reduced .sug:hover, .reduced .sug:active { transform: none; }
    .sug:focus { outline: none; }
    .sug .gi { width: 18px; display: flex; justify-content: center; flex: none; }
    .sug .gi .sfg { background: var(--sy-muted); }
    .sug .tx { display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; overflow: hidden; }
    .wl .rc { display: flex; flex-direction: column; gap: 4px; }
    .wl .rc .h { font-size: calc(11px * var(--zoom)); font-weight: 500; color: var(--sy-muted); padding-bottom: 2px; }
    .rrow { -webkit-appearance: none; appearance: none; border: 0; margin: 0; font: inherit; font-size: var(--fs-callout); text-align: left; cursor: default;
      display: flex; align-items: center; gap: 8px; padding: 5px 6px; border-radius: 7px; background: transparent; color: var(--sy-text);
      transition: background-color .2s ease-out; -webkit-user-select: none; user-select: none; }
    .rrow:hover { background: color-mix(in srgb, var(--sy-text) 6%, transparent); }
    .rrow:active { opacity: .7; }
    .rrow:focus { outline: none; }
    .rrow .d { color: var(--sy-dim); flex: none; display: inline-flex; }
    .rrow .t { flex: 1 1 auto; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; margin-right: 0; }
    .rrow .r { font-size: var(--fs-caption); color: var(--sy-dim); flex: none; }
    .wl .hints { display: flex; gap: 14px; flex-wrap: wrap; }
    .wl .hint { display: inline-flex; align-items: center; gap: 5px; font-size: var(--fs-caption); color: var(--sy-muted); }
    .kc { display: inline-flex; align-items: center; justify-content: center; box-sizing: border-box; padding: 0 6px;
      min-width: calc(22px * var(--zoom)); min-height: calc(20px * var(--zoom)); font-family: var(--mono); font-size: calc(11px * var(--zoom));
      font-weight: 500; color: var(--sy-text); background: var(--sy-raised); border-radius: 4px; box-shadow: inset 0 0 0 1px var(--sy-line-strong); }

    /* ---------- footer transitions (.pop = opacity + 4px, working = opacity) ---------- */
    .e[data-kind="created-pr"].enter, .e[data-kind="budget"].enter, .e[data-kind="error"].enter { transform: translateY(4px); }
    .e[data-kind="created-pr"].entered, .e[data-kind="budget"].entered, .e[data-kind="error"].entered {
      transition: opacity .32s var(--py-ease), transform .32s var(--py-ease); }
    .e[data-kind="working"].enter { transform: none; }
    .e[data-kind="working"].entered { transition: opacity .2s ease-out; }
    .reduced .e[data-kind].enter { transform: none; }
    """#

    // MARK: JS

    static let js = #"""
    const Z = n => 'calc(' + n + 'px * var(--zoom))';
    // SF Symbol with a CSS-length size (so it follows the chat zoom like `.font(...)` does).
    function sfz(name, size, weight, extra) {
      return '<span class="sfg' + (extra ? ' ' + extra : '') + '" aria-hidden="true" style="--sf:url(pyres://sf/' + encodeURIComponent(name) +
        '?w=' + (weight || 'regular') + ');width:' + size + ';height:' + size + '"></span>';
    }
    const btn = (label, cls, act, extra) => '<button type="button" class="pb' + (cls ? ' ' + cls : '') + '" data-act="' + act + '"' + (extra || '') + '>' + label + '</button>';

    // ---------- PullYard logo mark (PullYardLogoMark: staged draw-on via `progress`) ----------
    let logoSeq = 0;
    const easeInOut = x => { const t = Math.min(1, Math.max(0, x)); return t < .5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2; };
    function logoSVG(size) {
      const id = 'pyhull' + (++logoSeq);
      const h = size * 500 / 750;
      const tr = ' pathLength="1"';
      return '<svg class="pylogo" width="' + size + '" height="' + h + '" viewBox="150 370 750 500" aria-hidden="true">' +
        '<defs><linearGradient id="' + id + '" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="rgb(251,113,133)"/><stop offset="1" stop-color="rgb(214,31,78)"/></linearGradient></defs>' +
        '<g fill="none" stroke-linecap="round">' +
        '<path data-p="nodes"' + tr + ' d="M240 500A34 34 0 1 1 172 500A34 34 0 1 1 240 500Z" stroke="rgb(167,139,250)" stroke-width="18"/>' +
        '<path data-p="nodes"' + tr + ' d="M240 772A34 34 0 1 1 172 772A34 34 0 1 1 240 772Z" stroke="rgb(56,189,248)" stroke-width="18"/>' +
        '<path data-p="curves"' + tr + ' d="M240 500C392 500 420 636 520 636" stroke="rgb(167,139,250)" stroke-width="24"/>' +
        '<path data-p="curves"' + tr + ' d="M240 772C392 772 420 636 520 636" stroke="rgb(56,189,248)" stroke-width="24"/>' +
        '</g>' +
        '<g data-p="hullFill">' +
        '<path d="M470 566L866 566L800 728L540 728Z" fill="url(#' + id + ')"/>' +
        '<path d="M470 566L866 566L857 590L480 590Z" fill="rgb(254,205,211)"/>' +
        '<circle cx="770" cy="642" r="15" fill="rgb(254,205,211)"/>' +
        '</g>' +
        '<path data-p="hullLine"' + tr + ' d="M470 566L866 566L800 728L540 728Z" fill="none" stroke="rgb(251,113,133)" stroke-width="14" stroke-linecap="round" stroke-linejoin="round" opacity="0.15"/>' +
        '<g data-p="cabin">' +
        '<rect x="702" y="392" width="40" height="86" rx="8" fill="rgb(226,232,240)"/>' +
        '<rect x="702" y="392" width="40" height="20" rx="6" fill="rgb(251,113,133)"/>' +
        '<rect x="584" y="462" width="176" height="104" rx="16" fill="rgb(248,250,252)"/>' +
        '<rect x="584" y="540" width="176" height="26" fill="rgb(226,232,240)"/>' +
        '<rect x="610" y="488" width="38" height="34" rx="8" fill="rgb(30,41,59)"/>' +
        '<rect x="664" y="488" width="38" height="34" rx="8" fill="rgb(30,41,59)"/>' +
        '</g>' +
        '<g fill="none" stroke-linecap="round">' +
        '<path data-p="waves"' + tr + ' d="M560 786C620 770 660 802 720 786C780 770 820 770 870 786" stroke="rgba(125,211,252,.55)" stroke-width="12"/>' +
        '<path data-p="waves2"' + tr + ' d="M600 836C650 822 690 848 740 836C790 824 820 822 850 836" stroke="rgba(125,211,252,.32)" stroke-width="10"/>' +
        '</g></svg>';
    }
    function logoSet(svg, progress) {
      const st = (a, b) => easeInOut((progress - a) / (b - a));
      const nodes = st(0, .22), curves = st(.14, .48), hullLine = st(.40, .68), hullFill = st(.58, .78), cabin = st(.66, .86), waves = st(.74, 1);
      const trim = (el, p) => { el.style.strokeDasharray = p + ' 2'; el.style.visibility = p > 0 ? '' : 'hidden'; };
      for (const el of svg.querySelectorAll('[data-p="nodes"]')) trim(el, nodes);
      for (const el of svg.querySelectorAll('[data-p="curves"]')) trim(el, curves);
      const hl = svg.querySelector('[data-p="hullLine"]'); trim(hl, hullLine); hl.setAttribute('opacity', 1 - hullFill * .85);
      svg.querySelector('[data-p="hullFill"]').setAttribute('opacity', hullFill);
      const cab = svg.querySelector('[data-p="cabin"]');
      cab.setAttribute('opacity', cabin);
      cab.setAttribute('transform', 'translate(0 566) scale(1 ' + (.6 + .4 * cabin) + ') translate(0 -566)');
      trim(svg.querySelector('[data-p="waves"]'), waves);
      trim(svg.querySelector('[data-p="waves2"]'), Math.max(0, waves - .15) / .85);
    }
    // DrawnLogoMark: draws on once per key per app run, then stays drawn.
    const drawnLogos = window.__pyDrawnLogos || (window.__pyDrawnLogos = new Set());
    function drawOn(svg, key, duration) {
      if (py.reduced || drawnLogos.has(key)) { logoSet(svg, 1); return; }
      drawnLogos.add(key);
      logoSet(svg, 0);
      const t0 = performance.now();
      const step = now => {
        const t = (now - t0) / 1000 / duration;
        logoSet(svg, easeInOut(t));
        if (t < 1 && svg.isConnected) requestAnimationFrame(step); else logoSet(svg, 1);
      };
      requestAnimationFrame(step);
    }

    // PYLoader(.inline): the logo's branches drawing on and off (LogoBranchesView, 1.8 s cycle).
    function branchesLoader(side) {
      const sw = Math.max(1.4, side / 9) / Math.min(side / 372, side / 364);
      const a = ' pathLength="1" stroke-width="' + sw.toFixed(2) + '"';
      return '<svg class="pyl' + (py.reduced ? '' : ' anim') + '" width="' + side + '" height="' + side + '" viewBox="160 454 372 364" aria-label="Working">' +
        '<path class="v n"' + a + ' d="M240 500A34 34 0 1 1 172 500A34 34 0 1 1 240 500Z"/>' +
        '<path class="a n"' + a + ' d="M240 772A34 34 0 1 1 172 772A34 34 0 1 1 240 772Z"/>' +
        '<path class="v c"' + a + ' d="M240 500C392 500 420 636 520 636"/>' +
        '<path class="a c"' + a + ' d="M240 772C392 772 420 636 520 636"/></svg>';
    }
    // WakeLoader: three little wave arcs bobbing in sequence.
    function wakeLoader() {
      const cols = ['rgb(56,189,248)', 'rgb(110,166,250)', 'rgb(167,139,250)'];
      let s = '<svg class="wake' + (py.reduced ? '' : ' anim') + '" viewBox="0 0 20 12" aria-label="Running">';
      for (let i = 0; i < 3; i++) {
        const x = 20 * (.12 + .3 * i), y = 12 * .62;
        s += '<path d="M' + (x - 3) + ' ' + y + 'Q' + x + ' ' + (y - 3) + ' ' + (x + 3) + ' ' + y + '" stroke="' + cols[i] + '" style="animation-delay:' + (i * .1375) + 's"/>';
      }
      return s + '</svg>';
    }

    // ---------- notices ----------
    py.renderers.notice = (el, d) => {
      const key = (d.interrupted ? 'i' : d.error ? 'e' : 'n') + '\u0000' + d.text;
      if (el._k === key) return;
      el._k = key;
      if (d.interrupted) {
        el.innerHTML = '<div class="nt-int"><span>' + sfz('stop.circle', 'var(--fs-caption)') + '<span>Interrupted</span></span></div>';
      } else {
        el.innerHTML = '<div class="nt' + (d.error ? ' err' : '') + '"><span class="ln"></span><span class="tx">' + py.esc(d.text) +
          '</span><span class="ln"></span></div>';
        el.querySelector('.tx').title = d.text || '';
      }
    };

    // ---------- agent turn mark ----------
    py.hooks.afterRender.push((w, e) => {
      let m = null;
      for (const ch of w.children) if (ch.classList.contains('turn-mark')) { m = ch; break; }
      if (e.start) {
        if (!m) {
          m = document.createElement('div');
          m.className = 'turn-mark';
          m.setAttribute('aria-hidden', 'true');
          m.innerHTML = logoSVG(20) + '<span class="lbl">Agent</span>';
          w.insertBefore(m, w.lastChild);
        }
      } else if (m) m.remove();
    });

    // ---------- permission / question card ----------
    const QA = {
      sep: ', ',
      parts(answer, labels) {
        let rest = answer || '';
        const picked = [];
        if (!rest) return { picked, other: '' };
        for (const label of labels) {
          if (rest === label) { picked.push(label); rest = ''; }
          else if (rest.startsWith(label + QA.sep)) { picked.push(label); rest = rest.slice(label.length + QA.sep.length); }
        }
        return { picked, other: rest };
      },
      contains(answer, label, multi) {
        return multi ? (QA.parts(answer, [label]).picked.includes(label) || (answer || '').split(QA.sep).includes(label)) : answer === label;
      },
      toggled(answer, label, multi, labels) {
        if (!multi) return label;
        const cur = QA.parts(answer, labels);
        const picked = cur.picked.slice();
        const i = picked.indexOf(label);
        if (i >= 0) picked.splice(i, 1); else picked.push(label);
        const ordered = labels.filter(l => picked.includes(l));
        return ordered.concat(cur.other ? [cur.other] : []).join(QA.sep);
      },
      other(answer, labels, multi) {
        if (multi) return QA.parts(answer, labels).other;
        return labels.includes(answer || '') ? '' : (answer || '');
      },
      settingOther(answer, other, labels, multi) {
        if (!multi) return other;
        return QA.parts(answer, labels).picked.concat(other ? [other] : []).join(QA.sep);
      },
    };

    function permBody(d) {
      if (d.tool === 'AskUserQuestion') {
        let h = '';
        (d.questions || []).forEach((q, qi) => {
          h += '<div class="qs"><div class="q">' + py.esc(q.q) + '</div>';
          (q.options || []).forEach((o, oi) => {
            h += '<button type="button" class="opt" data-act="opt" data-qi="' + qi + '" data-oi="' + oi + '"><span class="mk"></span><span class="bd"><span>' +
              py.esc(o.label) + '</span>' + (o.desc != null ? '<span class="od">' + py.esc(o.desc) + '</span>' : '') + '</span></button>';
          });
          h += '<div class="pc-row"><input class="pf" type="text" placeholder="Other…" data-k="other:' + qi + '" data-qi="' + qi + '"></div></div>';
        });
        h += '<div class="pc-row">' + btn('Submit', 'pro', 'submit') + btn('Skip', '', 'skip') + '</div>';
        return h;
      }
      const deny = ph => '<div class="pc-row"><input class="pf" type="text" placeholder="' + py.esc(ph) + '" data-k="fb">' + btn('Deny', '', 'deny') + '</div>';
      if (d.tool === 'ExitPlanMode') {
        return '<div class="q">Claude has a plan. Start implementing?</div>' +
          '<div class="pc-row">' + btn('Yes, auto-accept edits', 'pro', 'plan', ' data-mode="acceptEdits"') +
          btn('Yes, ask before edits', '', 'plan', ' data-mode="default"') + '<span class="pc-sp"></span></div>' +
          deny('What to change in the plan…');
      }
      let h = '<div class="hd"><span class="ic">' + sfz('hand.raised.fill', Z(12), 'semibold') + '</span><div class="tt"><div class="q">' +
        py.esc(d.question) + '</div>' + (d.description ? '<div class="ds">' + py.esc(d.description) + '</div>' : '') + '</div></div>';
      if (d.command) h += '<div class="cmd"><pre>' + py.esc(d.command) + '</pre></div>';
      if (d.path != null) h += '<div class="path">' + sfz('doc.text', 'var(--fs-caption)') + '<span class="tx"><bdi>' + py.esc(d.path) + '</bdi></span></div>';
      h += '<div class="pc-row">' + btn('<span>Allow</span><span class="kbd">⌘↩</span>', 'pro perm-allow', 'allow', ' style="--tint:var(--sy-green-fill)"');
      (d.suggestions || []).forEach((s, i) => {
        h += btn('<span class="t">Always allow ' + py.esc(s) + '</span>', '', 'always', ' data-i="' + i + '" title="' + py.esc("Allow, and don't ask again for " + s) + '"');
      });
      h += '<span class="pc-sp"></span></div>' + deny('No — tell Claude what to do instead…');
      return h;
    }

    // Selection marks, Other… fields and the Submit state from `st.answers`.
    function permRefresh(card, d, st, except) {
      if (d.tool !== 'AskUserQuestion') return;
      const qs = d.questions || [];
      for (const b of card.querySelectorAll('.opt')) {
        const q = qs[+b.dataset.qi], o = q.options[+b.dataset.oi];
        const on = QA.contains(st.answers[q.q], o.label || '', q.multi);
        const icon = q.multi ? (on ? 'checkmark.square.fill' : 'square') : (on ? 'largecircle.fill.circle' : 'circle');
        if (b._icon !== icon) {
          b._icon = icon;
          b.querySelector('.mk').innerHTML = sfz(icon, 'var(--fs-body)');
          b.classList.toggle('on', on);
          b.setAttribute('aria-pressed', on ? 'true' : 'false');
        }
      }
      for (const f of card.querySelectorAll('input[data-qi]')) {
        if (f === except) continue;
        const q = qs[+f.dataset.qi];
        const v = QA.other(st.answers[q.q], q.labels || [], q.multi);
        if (f.value !== v) f.value = v;
      }
      const submit = card.querySelector('[data-act="submit"]');
      if (submit) submit.disabled = qs.some(q => !(st.answers[q.q] || ''));
    }

    function permSend(card, act, extra) {
      const d = card._d, st = card._st;
      const p = Object.assign({ id: d.id }, extra || {});
      py.send('cards.' + act, p);
    }

    function permBuild(d, st) {
      const card = document.createElement('div');
      card.className = 'perm';
      card.innerHTML = permBody(d);
      card._d = d; card._st = st;
      const fb = card.querySelector('input[data-k="fb"]');
      if (fb) fb.value = st.feedback || '';
      permRefresh(card, d, st);

      card.addEventListener('click', e => {
        const b = e.target.closest('[data-act]');
        if (!b || !card.contains(b) || b.disabled) return;
        const d = card._d, st = card._st;
        switch (b.dataset.act) {
          case 'allow': permSend(card, 'allow'); break;
          case 'always': permSend(card, 'allow', { always: +b.dataset.i }); break;
          case 'plan': permSend(card, 'allowPlan', { mode: b.dataset.mode }); break;
          case 'deny': permSend(card, 'deny', { message: st.feedback || '' }); break;
          case 'skip': permSend(card, 'skip'); break;
          case 'submit': {
            const answers = {};
            for (const k of Object.keys(st.answers)) answers[k] = st.answers[k];
            permSend(card, 'submit', { answers });
            break;
          }
          case 'opt': {
            const q = d.questions[+b.dataset.qi], o = q.options[+b.dataset.oi];
            st.answers[q.q] = QA.toggled(st.answers[q.q], o.label || '', q.multi, q.labels || []);
            permRefresh(card, d, st);
            break;
          }
        }
      });
      card.addEventListener('input', e => {
        const f = e.target;
        if (!(f instanceof HTMLInputElement)) return;
        const d = card._d, st = card._st;
        if (f.dataset.k === 'fb') st.feedback = f.value;
        else if (f.dataset.qi != null) {
          const q = d.questions[+f.dataset.qi];
          st.answers[q.q] = QA.settingOther(st.answers[q.q], f.value, q.labels || [], q.multi);
          permRefresh(card, d, st, f);
        }
        saveSel(st, f);
      });
      card.addEventListener('keydown', e => {
        const f = e.target;
        if (f instanceof HTMLInputElement && f.dataset.k === 'fb' && e.key === 'Enter' && !e.isComposing && !e.metaKey && !e.shiftKey && !e.altKey && !e.ctrlKey) {
          e.preventDefault();
          permSend(card, 'deny', { message: card._st.feedback || '' });
        }
      });
      card.addEventListener('focusin', e => { if (e.target.dataset && e.target.dataset.k) { card._st.focus = e.target.dataset.k; saveSel(card._st, e.target); } });
      card.addEventListener('focusout', e => {
        // A real blur (focus moved elsewhere). Removal of the node by a re-render doesn't fire this
        // in WebKit, so the focus survives a rebuild.
        if (e.target.dataset && e.target.dataset.k === card._st.focus && e.target.isConnected) card._st.focus = null;
      });
      card.addEventListener('select', e => saveSel(card._st, e.target), true);
      card.addEventListener('keyup', e => saveSel(card._st, e.target));
      card.addEventListener('mouseup', e => saveSel(card._st, e.target));
      return card;
    }
    function saveSel(st, f) {
      if (f instanceof HTMLInputElement && f.dataset.k) st.sel = [f.dataset.k, f.selectionStart, f.selectionEnd];
    }
    function restoreFocus(card, st) {
      if (!st.focus) return;
      const a = document.activeElement;
      if (a && a !== document.body && a.isConnected) return;
      const f = card.querySelector('input[data-k="' + st.focus + '"]');
      if (!f) return;
      f.focus({ preventScroll: true });
      if (st.sel && st.sel[0] === st.focus) { try { f.setSelectionRange(st.sel[1], st.sel[2]); } catch (e) {} }
    }

    py.renderPermission = (slot, d, entryId) => {
      if (!d || !d.id || d.resolved) {
        if (slot.firstChild) slot.textContent = '';
        slot._pk = null;
        return;
      }
      const st = py.state('perm:' + d.id);
      if (!st.answers) st.answers = {};
      if (st.feedback == null) st.feedback = '';
      const key = JSON.stringify([d.id, d.tool, d.question, d.description, d.command, d.path, d.suggestions, d.questions]);
      let card = slot.firstElementChild;
      if (!card || !card.classList.contains('perm') || slot._pk !== key) {
        slot.textContent = '';
        card = permBuild(d, st);
        slot.append(card);
        slot._pk = key;
        restoreFocus(card, st);
        py.follow();
      }
      card._d = d;
      card.dataset.first = d.first ? '1' : '';
    };

    // ---------- footer: created PR ----------
    py.renderers['created-pr'] = (el, d) => {
      if (!el._b) {
        el._b = true;
        el.innerHTML = '<div class="cpr"><span class="tile">' + sfz('arrow.triangle.pull', '16.5px', 'semibold') + '</span>' +
          '<div class="tt"><b></b><span></span></div>' +
          '<div class="bt">' + btn('Copy Link', 'sm', 'copy') + btn('Open in PullYard', 'sm pro', 'open', ' style="--tint:var(--sy-agent-fill)"') + '</div></div>';
        el.addEventListener('click', e => {
          const b = e.target.closest('[data-act]');
          if (!b) return;
          py.send(b.dataset.act === 'copy' ? 'cards.copyPR' : 'cards.openPR', { url: el._d.url });
          if (b.dataset.act === 'copy') {
            if (!b._idle) b._idle = b.innerHTML;
            b.innerHTML = py.sf('checkmark', 11) + ' Copied';
            clearTimeout(b._t);
            b._t = setTimeout(() => { b.innerHTML = b._idle; }, 1200);
          }
        });
      }
      el._d = d;
      el.querySelector('.tt b').textContent = d.title || '';
      el.querySelector('.tt span').textContent = d.repo || '';
    };

    // ---------- footer: working indicator ----------
    const elapsed = s => { s = Math.max(0, Math.floor(s)); return s < 60 ? s + 's' : Math.floor(s / 60) + 'm ' + (s % 60) + 's'; };
    function tickElapsed() {
      const now = Date.now();
      for (const n of document.querySelectorAll('.wk .el[data-start]')) {
        const t = elapsed((now - +n.dataset.start) / 1000);
        if (n.textContent !== t) n.textContent = t;
      }
    }
    setInterval(tickElapsed, 1000);
    py.renderers.working = (el, d) => {
      if (!el._b) {
        el._b = true;
        el.innerHTML = '<div class="wk"><div class="pill"><span class="ld">' + branchesLoader(16) + '</span><span class="tx"></span><span class="el"></span></div>' +
          '<span class="pc-sp"></span>' + btn('Stop', 'sm wk-stop', 'stop', ' title="Stop the agent (Esc)"') + '</div>';
        el.querySelector('.wk-stop').addEventListener('click', () => py.send('cards.stop'));
      }
      const tx = el.querySelector('.tx');
      el._want = d.text || '';
      if (el._shownAt == null) {
        tx.textContent = el._want;
        el._shownAt = Date.now();
      } else if (tx.textContent !== el._want && !el._tm) {
        const swap = () => {
          el._tm = null;
          if (tx.textContent === el._want) return;
          tx.textContent = el._want;
          el._shownAt = Date.now();
          tx.classList.remove('rise');
          void tx.offsetWidth;
          tx.classList.add('rise');
        };
        el._tm = setTimeout(swap, Math.max(0, 600 - (Date.now() - el._shownAt)));
      }
      const n = el.querySelector('.el');
      if (d.start != null) {
        const s = String(Math.round(d.start));
        if (n.dataset.start !== s) { n.dataset.start = s; n.textContent = elapsed((Date.now() - d.start) / 1000); }
      } else if (n.dataset.start) { delete n.dataset.start; n.textContent = ''; }
    };

    // ---------- footer: budget paused ----------
    py.renderers.budget = (el, d) => {
      if (!el._b) {
        el._b = true;
        el.innerHTML = '<div class="bud"><span class="ic">' + sfz('dollarsign.circle.fill', 'var(--fs-body)') + '</span>' +
          '<div class="tt"><b></b><span>New messages wait until you continue. Change the limit in Settings › Agents.</span></div>' +
          btn('', 'sm pro', 'continue', ' style="--tint:var(--sy-amber)"') + '</div>';
        el.querySelector('[data-act="continue"]').addEventListener('click', () => py.send('cards.continueBudget'));
      }
      el.querySelector('.tt b').textContent = d.title || '';
      el.querySelector('[data-act="continue"]').textContent = d.button || '';
    };

    // ---------- footer: error banner ----------
    py.renderers.error = (el, d) => {
      const key = JSON.stringify([d.text, d.auth, d.waiting]);
      if (el._k === key) return;
      el._k = key;
      let h = '<div class="eb">';
      if (d.auth) {
        h += '<div class="lb head">' + sfz('person.crop.circle.badge.exclamationmark', 'var(--fs-body)') + '<span>Claude sign-in expired</span></div>' +
          '<div class="msg">' + (d.waiting ? 'Finish signing in in Terminal. The session picks up where it stopped.' : 'Sign in again and the session resumes where it stopped.') + '</div>' +
          '<div class="raw">' + py.esc(d.text) + '</div>';
      } else {
        h += '<div class="lb">' + sfz('exclamationmark.triangle.fill', 'var(--fs-body)') + '<span>' + py.esc(d.text) + '</span></div>';
      }
      h += '<div class="pc-row">';
      if (d.auth) {
        h += btn((d.waiting ? wakeLoader() : '') + '<span>' + (d.waiting ? 'Waiting for sign-in…' : 'Sign in again') + '</span>', 'sm pro', 'signIn',
          ' style="--tint:var(--sy-agent-fill)"' + (d.waiting ? ' disabled' : ''));
      }
      // Native "Restart session" runs `reconnect ?? retry`, i.e. reconnect.
      h += btn('Restart session', 'sm', 'reconnect') + '</div></div>';
      el.innerHTML = h;
      if (!el._b) {
        el._b = true;
        el.addEventListener('click', e => {
          const b = e.target.closest('[data-act]');
          if (b && !b.disabled) py.send('cards.' + b.dataset.act);
        });
      }
    };

    // ---------- footer: welcome ----------
    py.renderers.welcome = (el, d) => {
      const key = JSON.stringify(d);
      if (el._k === key) return;
      el._k = key;
      let chips = '';
      if (d.branch != null) {
        const chip = (text, icon, color) => '<span class="chip" style="--c:' + color + '">' + sfz(icon, Z(10), 'semibold') + '<span>' + py.esc(text) + '</span></span>';
        chips += chip(d.branch, 'arrow.triangle.branch', 'var(--sy-muted)');
        if (d.changes > 0) chips += chip(d.changes + ' changed', 'pencil', 'var(--sy-amber-ink)');
        if (d.ahead > 0) chips += chip(d.ahead + ' unpushed', 'arrow.up', 'var(--sy-coral-ink)');
      } else {
        chips = '<span class="folder"><bdi>' + py.esc(d.folder) + '</bdi></span>';
      }
      let h = '<div class="wl' + (d.brand ? ' brand' : '') + '">' +
        '<div class="hd"><span class="lg"></span><div class="tt"><div class="name">' + py.esc(d.name) + '</div><div class="chips">' + chips + '</div></div></div>' +
        '<div class="tag">Describe a task. The agent reads the code, proposes changes and asks before acting.</div><div class="grid">';
      (d.suggestions || []).forEach((s, i) => {
        h += '<button type="button" class="sug" data-i="' + i + '"><span class="gi">' + sfz(s.icon, 'var(--fs-callout)') + '</span><span class="tx">' + py.esc(s.title) + '</span></button>';
      });
      h += '</div>';
      if ((d.recent || []).length) {
        h += '<div class="rc"><div class="h">Recent in this project</div>';
        for (const r of d.recent) {
          h += '<button type="button" class="rrow" data-id="' + py.esc(r.id) + '"><span class="d">' + sfz('clock.arrow.circlepath', 'var(--fs-callout)') +
            '</span><span class="t">' + py.esc(r.title) + '</span><span class="r">' + py.esc(r.rel) + '</span><span class="d">' + sfz('arrow.right', Z(9), 'semibold') + '</span></button>';
        }
        h += '</div>';
      }
      const hint = (k, l) => '<span class="hint"><span class="kc">' + py.esc(k) + '</span>' + l + '</span>';
      h += '<div class="hints">' + hint('/', 'commands') + hint('@', 'files') + hint('⇧↩', 'new line') + hint('⌘V', 'screenshot') + hint('⇧⌘K', 'switch session') + '</div></div>';
      // Keep the already-drawn logo across re-renders (git status changes re-render the card).
      const old = el.querySelector('.hd .lg svg');
      el.innerHTML = h;
      const slot = el.querySelector('.hd .lg');
      if (old) slot.append(old);
      else { slot.innerHTML = logoSVG(64); drawOn(slot.firstChild, d.key, 1.4); }
      el._d = d;
      if (!el._b) {
        el._b = true;
        el.addEventListener('click', e => {
          const s = e.target.closest('.sug');
          if (s) { const sg = el._d.suggestions[+s.dataset.i]; if (sg) py.send('cards.suggest', { prompt: sg.prompt }); return; }
          const r = e.target.closest('.rrow');
          if (r) py.send('cards.resume', { id: r.dataset.id });
        });
      }
    };

    // ---------- keyboard (while the page has focus) ----------
    document.addEventListener('keydown', e => {
      if (e.defaultPrevented || e.isComposing) return;
      // ⌘↩ allows the oldest pending permission (native keyboardShortcut on its Allow button).
      if (e.key === 'Enter' && e.metaKey && !e.shiftKey && !e.altKey && !e.ctrlKey) {
        const b = document.querySelector('.perm[data-first="1"] .perm-allow');
        if (b) { e.preventDefault(); b.click(); }
        return;
      }
      // Esc stops the agent (native keyboardShortcut(.escape) on the working indicator's Stop).
      if (e.key === 'Escape' && !e.metaKey && !e.shiftKey && !e.altKey && !e.ctrlKey) {
        const b = document.querySelector('.wk-stop');
        if (b) { e.preventDefault(); b.click(); }
      }
    });
    """#
}
