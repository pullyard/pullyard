import AppKit
import SwiftUI

/// Tool calls: single tool cards, grouped tool runs, details, diffs, todo lists, outputs, images.
///
/// Port of `ToolCallView` / `ToolDetails` / `InlineDiff` / `TodoListView` / `MonoOutputText`
/// (ChatViews.swift, ChatOutputText.swift), `ToolGroupView` / `ThinkingStepRow` / `ToolRowView` /
/// `ToolKindDots` (ChatToolGroups.swift) and `ToolImageStrip` (ChatAttachments.swift).
///
/// Expansion lives in `chat.expandedTools` so it survives tab switches:
/// - group: `"g" + id` (plus any member call id, as native);
/// - group row / Task child / thinking step: the call id / `"k" + text id` (as native);
/// - single tool card (native keeps it in `@State`): explicit `web.card.open:` / `web.card.closed:`
///   keys over the native default (Edit/Write/plan/todos and pending permissions start open);
/// - inline diff "Show N more lines": `web.diff.all:` key.
/// Details are serialized only while expanded, which keeps streaming re-serialization cheap.
enum WebChatTools: WebChatModule {
    private static func cardOpenKey(_ id: String) -> String { "web.card.open:" + id }
    private static func cardClosedKey(_ id: String) -> String { "web.card.closed:" + id }
    private static func diffAllKey(_ id: String) -> String { "web.diff.all:" + id }
    private static let outputLimit = 120_000
    private static let diffLimit = 60

    // MARK: - Serializers

    @MainActor static func serializeTool(_ call: ChatToolCall, ctx: WebChatContext) -> [String: Any] {
        let open = cardOpen(call, chat: ctx.chat)
        let pending = call.permission.map { !$0.resolved } ?? false
        var d: [String: Any] = [
            "id": call.id,
            "sid": "c" + call.id,
            "status": status(call.status),
            "pending": pending,
            "icon": ToolPresentation.icon(call.name),
            "title": ToolPresentation.title(call),
            "summary": ToolPresentation.summary(call, folder: ctx.folder),
            "expanded": open,
        ]
        if let s = ToolPresentation.diffStat(call) { d["stat"] = [s.additions, s.deletions] }
        if ToolStopButton.shows(call) { d["stop"] = stopTip(call) }
        if open { d["details"] = details(call, ctx: ctx) }
        if let p = call.permission, !p.resolved {
            d["permission"] = WebChatCards.serializePermission(p, call: call, ctx: ctx)
        }
        return d
    }

    @MainActor static func serializeGroup(id: String, steps: [ToolStep], ctx: WebChatContext) -> [String: Any] {
        let calls = steps.compactMap(\.call)
        let imgs = images(calls, ctx: ctx)
        let ids = calls.map(\.id)
        if steps.count == 1, let call = steps.first?.call {
            return ["id": id, "single": true, "row": row(call, framed: false, ctx: ctx), "images": imgs, "calls": ids]
        }
        let expanded = ctx.chat.expandedTools
        let open = expanded.contains("g" + id) || calls.contains { expanded.contains($0.id) }
        var d: [String: Any] = [
            "id": id,
            "single": false,
            "expanded": open,
            "images": imgs,
            "calls": ids,
            "running": calls.contains { $0.status == .running },
            "dots": dots(calls),
            "failed": calls.filter { $0.status == .error }.count,
        ]
        if let running = calls.last(where: { $0.status == .running }) {
            d["active"] = "Running: " + ToolGrouping.title(running, folder: ctx.folder)
        } else {
            d["label"] = ToolGrouping.label(calls)
        }
        if open {
            d["rows"] = steps.map { step -> [String: Any] in
                switch step {
                case .call(let call):
                    return row(call, framed: true, ctx: ctx)
                case .thinking(let t):
                    let key = "k" + t.id
                    let o = expanded.contains(key)
                    var r: [String: Any] = ["sid": key, "key": key, "thinking": true, "expanded": o]
                    if o { r["text"] = t.text }
                    return r
                }
            }
        }
        return d
    }

    /// `ToolRowView` (framed inside a group box / Task child list, unframed for a one-step group).
    @MainActor private static func row(_ call: ChatToolCall, framed: Bool, ctx: WebChatContext) -> [String: Any] {
        let open = ctx.chat.expandedTools.contains(call.id)
        let taskState: ChatTaskState? = ChatSession.taskTools.contains(call.name) ? ChatTaskState(call) : nil
        let glyph: String
        if taskState?.isActive == true, call.status != .running {
            glyph = "wake"
        } else {
            switch call.status {
            case .running: glyph = "wake"
            case .error: glyph = "error"
            case .denied: glyph = "denied"
            case .done: glyph = ""
            }
        }
        var r: [String: Any] = [
            "sid": "c" + call.id,
            "id": call.id,
            "framed": framed,
            "glyph": glyph,
            "icon": ToolPresentation.icon(call.name),
            "tint": tint(call.name),
            "title": ToolGrouping.title(call, folder: ctx.folder),
            "running": call.status == .running,
            "expanded": open,
            "tip": ToolGrouping.tip(call, folder: ctx.folder),
        ]
        if let hint = ToolGrouping.commandHint(call) { r["hint"] = hint }
        if let s = ToolPresentation.diffStat(call) { r["stat"] = [s.additions, s.deletions] }
        if taskState == .stopped { r["task"] = "Stopped" } else if taskState == .stopping { r["task"] = "Stopping…" }
        if ToolStopButton.shows(call) { r["stop"] = stopTip(call) }
        if open {
            if call.name == "Task" || call.name == "Agent" {
                r["kids"] = call.children.map { row($0, framed: true, ctx: ctx) }
                if let text = call.resultText ?? call.agentText, !text.isEmpty { r["md"] = text }
            } else {
                r["details"] = details(call, ctx: ctx)
            }
        }
        return r
    }

    /// `ToolDetails` as a list of blocks the page renders in a column (spacing 8).
    @MainActor private static func details(_ call: ChatToolCall, ctx: WebChatContext) -> [[String: Any]] {
        let folder = ctx.folder
        let view = ToolDetails(call: call, folder: folder)
        var out: [[String: Any]] = []
        func output(_ text: String?, title: String? = nil) {
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            var b: [String: Any] = ["t": "out", "text": clip(text)]
            if let title { b["title"] = title }
            out.append(b)
        }
        switch call.name {
        case "Edit", "MultiEdit", "Write":
            if let path = call.string("file_path") {
                out.append(["t": "file", "rel": ToolPresentation.relative(path, folder), "path": path])
            }
            out.append(diff(view.diffLines, all: ctx.chat.expandedTools.contains(diffAllKey(call.id))))
        case "Bash":
            if let cmd = call.string("command") {
                out.append(["t": "mono", "text": clip("$ " + cmd), "size": 12, "max": 180])
            }
            output(view.bashOutput)
        case "TodoWrite":
            let todos = (call.input["todos"] as? [[String: Any]] ?? []).map { todo -> [String: Any] in
                ["s": todo["status"] as? String ?? "pending", "text": todo["content"] as? String ?? todo["subject"] as? String ?? ""]
            }
            out.append(["t": "todos", "items": todos])
        case "ExitPlanMode":
            out.append(["t": "md", "text": call.string("plan") ?? ""])
        case "AskUserQuestion":
            // While the question card is open it already shows each question above its options.
            let asking = call.permission.map { !$0.resolved } ?? false
            for q in asking ? [] : call.input["questions"] as? [[String: Any]] ?? [] {
                out.append(["t": "q", "text": q["question"] as? String ?? ""])
            }
            if let r = call.resultText { out.append(["t": "note", "text": clip(r)]) }
        case "Read":
            if let content = (call.structured?["file"] as? [String: Any])?["content"] as? String {
                output(content)
            } else {
                output(call.resultText)
            }
        default:
            if !call.input.isEmpty, JSONSerialization.isValidJSONObject(call.input),
               let data = try? JSONSerialization.data(withJSONObject: call.input, options: [.prettyPrinted, .sortedKeys]) {
                output(String(decoding: data, as: UTF8.self), title: "Input")
            }
            output(call.resultText, title: "Result")
        }
        return out
    }

    /// `InlineDiff` + `DiffLineView` rows: [kind, gutter, text]. 60 lines until "Show more".
    private static func diff(_ lines: [DiffLine], all: Bool) -> [String: Any] {
        let shown = all ? lines : Array(lines.prefix(diffLimit))
        let pad = { (s: String) in String(repeating: " ", count: max(0, 5 - s.count)) + s }
        let rows: [[String]] = shown.map { l in
            let kind: String
            switch l.kind {
            case .add: kind = "a"
            case .del: kind = "d"
            case .context: kind = "c"
            case .hunk: kind = "h"
            case .meta: kind = "m"
            }
            let gutter = pad(l.oldLine.map(String.init) ?? "") + " " + pad(l.newLine.map(String.init) ?? "") + "  "
            return [kind, gutter, l.text]
        }
        var b: [String: Any] = ["t": "diff", "lines": rows]
        if !all && lines.count > diffLimit { b["more"] = lines.count - diffLimit }
        return b
    }

    /// `ToolImageStrip` items (screenshots / images produced by tools).
    @MainActor private static func images(_ calls: [ChatToolCall], ctx: WebChatContext) -> [[String: Any]] {
        ToolImages.items(calls).compactMap { item -> [String: Any]? in
            if let url = item.url {
                // The id carries the file's modification stamp: bust WebKit's cache when it changes.
                let stamp = item.id.split(separator: "#").last.map(String.init) ?? ""
                return ["id": item.id, "src": ctx.fileURL(url.path) + "?v=" + stamp]
            }
            if let data = item.data {
                let mime = item.mediaType.isEmpty ? "image/png" : item.mediaType
                return ["id": item.id, "src": ctx.dataURL(data, mime: mime, key: "toolimg-" + item.id)]
            }
            return nil
        }
    }

    /// `ToolKindDots`: up to four distinct icons, tinted by the first tool that uses each.
    private static func dots(_ calls: [ChatToolCall]) -> [[String: String]] {
        var seen: [String] = []
        var names: [String: String] = [:]
        for c in calls {
            let icon = ToolPresentation.icon(c.name)
            if names[icon] == nil {
                names[icon] = c.name
                seen.append(icon)
            }
        }
        return seen.prefix(4).map { ["icon": $0, "tint": tint(names[$0] ?? "")] }
    }

    /// `ToolGrouping.tint` as a `--sy-*` token name.
    private static func tint(_ name: String) -> String {
        switch name {
        case "Bash", "BashOutput", "KillShell": return "sky"
        case "Read": return "violet"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "agent-accent"
        case "Grep", "Glob": return "teal"
        case "WebFetch", "WebSearch": return "indigo"
        case "Task", "Agent": return "amber"
        default: return "muted"
        }
    }

    private static func status(_ s: ChatToolCall.Status) -> String {
        switch s {
        case .running: return "running"
        case .done: return "done"
        case .error: return "error"
        case .denied: return "denied"
        }
    }

    private static func stopTip(_ call: ChatToolCall) -> String {
        call.taskId == nil ? "Stop — interrupts Claude's current turn" : "Stop this task"
    }

    private static func clip(_ text: String) -> String {
        guard text.utf16.count > outputLimit else { return text }
        return String(text.prefix(outputLimit)) + "\n…"
    }

    /// `ToolCallView`'s `open ?? defaultOpen`, with the explicit choice kept in `expandedTools`.
    @MainActor private static func cardOpen(_ call: ChatToolCall, chat: ChatSession) -> Bool {
        if chat.expandedTools.contains(cardOpenKey(call.id)) { return true }
        if chat.expandedTools.contains(cardClosedKey(call.id)) { return false }
        if call.permission?.resolved == false { return true }
        switch call.name {
        case "Edit", "MultiEdit", "Write", "ExitPlanMode", "TodoWrite": return true
        default: return false
        }
    }

    @MainActor private static func findCall(_ id: String, in chat: ChatSession) -> ChatToolCall? {
        func search(_ calls: [ChatToolCall]) -> ChatToolCall? {
            for c in calls {
                if c.id == id { return c }
                if let hit = search(c.children) { return hit }
            }
            return nil
        }
        for item in chat.items {
            if case .tool(let call) = item, let hit = search([call]) { return hit }
        }
        return nil
    }

    // MARK: - Actions

    @MainActor static func handle(_ action: String, payload: [String: Any], ctx: WebChatContext) {
        let chat = ctx.chat
        switch action {
        case "toggle":
            // Group rows, Task children and thinking steps (`ToolRowView` / `ThinkingStepRow`).
            guard let key = payload["key"] as? String, !key.isEmpty else { return }
            ChatExpand.toggle {
                if chat.expandedTools.contains(key) { chat.expandedTools.remove(key) } else { chat.expandedTools.insert(key) }
            }
        case "toggleGroup":
            guard let id = payload["id"] as? String else { return }
            let ids = payload["calls"] as? [String] ?? []
            let key = "g" + id
            let open = chat.expandedTools.contains(key) || ids.contains { chat.expandedTools.contains($0) }
            ChatExpand.toggle {
                if open {
                    chat.expandedTools.remove(key)
                    for c in ids { chat.expandedTools.remove(c) }
                } else {
                    chat.expandedTools.insert(key)
                }
            }
        case "toggleCard":
            guard let id = payload["id"] as? String, let call = findCall(id, in: chat) else { return }
            let open = cardOpen(call, chat: chat)
            chat.expandedTools.remove(cardOpenKey(id))
            chat.expandedTools.remove(cardClosedKey(id))
            chat.expandedTools.insert(open ? cardClosedKey(id) : cardOpenKey(id))
        case "showAll":
            guard let id = payload["id"] as? String else { return }
            chat.expandedTools.insert(diffAllKey(id))
        case "stop":
            guard let id = payload["id"] as? String, let call = findCall(id, in: chat) else { return }
            chat.stop(call)
        case "openFile":
            guard let path = payload["path"] as? String, !path.isEmpty else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        case "openImage":
            let ids = payload["calls"] as? [String] ?? []
            let index = (payload["index"] as? NSNumber)?.intValue ?? 0
            let calls = ids.compactMap { findCall($0, in: chat) }
            let items = ToolImages.items(calls)
            guard !items.isEmpty else { return }
            ChatPreviewItem.open(items, at: min(max(index, 0), items.count - 1))
        default:
            break
        }
    }

    // MARK: - CSS

    static let css = #"""
    .tl-i { width: 1em; height: 1em; vertical-align: -0.14em; }
    .tl-card, .tl-g { line-height: 1.25; }
    .tl-cbtn, .tl-rbtn, .tl-tbtn, .tl-gh, .tl-stop, .tl-link, .tl-thumb {
      -webkit-appearance: none; appearance: none; background: none; border: 0; margin: 0; padding: 0;
      font: inherit; color: inherit; text-align: left; cursor: default; -webkit-user-select: none; user-select: none; outline: none;
    }
    .tl-spacer { flex: 1 1 0; min-width: 0; }
    .tl-mid { display: flex; min-width: 0; overflow: hidden; white-space: pre; flex: 0 1 auto; }
    .tl-mid > .a { overflow: hidden; text-overflow: ellipsis; min-width: 0; flex: 0 1 auto; }
    .tl-mid > .b { flex: none; }
    .tl-chev { flex: none; display: inline-flex; color: var(--sy-dim); font-size: var(--fs-caption2);
      transition: transform .3s cubic-bezier(.2,.8,.2,1); }
    .tl-st { flex: none; display: inline-flex; }
    .tl-st.err { color: var(--sy-red); }
    .tl-st.denied, .tl-st.pwait { color: var(--sy-amber); }
    .tl-st.done { color: var(--sy-dim); }
    .tl-stat { flex: none; display: inline-flex; gap: 4px; font-size: var(--fs-caption); font-variant-numeric: tabular-nums; white-space: nowrap; }
    .tl-stat .p { color: var(--sy-green); }
    .tl-stat .m { color: var(--sy-red); }

    /* WakeLoader */
    .tl-wake { flex: none; width: 20px; height: 12px; overflow: visible; }
    .tl-wake path { fill: none; stroke-width: 2; stroke-linecap: round; opacity: .45;
      animation: tl-wake .625s ease-in-out infinite; }
    .reduced .tl-wake path { animation: none; opacity: .8; }
    @keyframes tl-wake { 0%, 100% { transform: translateY(0); opacity: .45; } 50% { transform: translateY(-3.4px); opacity: 1; } }

    /* ToolStopButton */
    .tl-stop { flex: none; width: 20px; height: 20px; border-radius: 50%; display: inline-flex; align-items: center; justify-content: center;
      font-size: 8px; color: var(--sy-red); background: color-mix(in srgb, var(--sy-red) 14%, transparent);
      transition: background-color .2s ease-out, color .2s ease-out; }
    .tl-stop:hover { color: #fff; background: color-mix(in srgb, var(--sy-red) 90%, transparent); }
    .tl-stop .tl-i { vertical-align: 0; }

    /* Expand / collapse (ChatExpand + .reveal) */
    .tl-col { display: grid; grid-template-rows: 0fr; transition: grid-template-rows .3s cubic-bezier(.2,.8,.2,1); }
    .tl-col.open { grid-template-rows: 1fr; }
    .tl-col-in { min-height: 0; overflow: hidden; opacity: 0; transform: translateY(-6px);
      transition: opacity .3s cubic-bezier(.2,.8,.2,1), transform .3s cubic-bezier(.2,.8,.2,1); }
    .tl-col:not(.open) > .tl-col-in { transform: translateY(-4px); }
    .tl-col.open > .tl-col-in { opacity: 1; transform: none; }
    .reduced .tl-col, .reduced .tl-col-in, .reduced .tl-chev { transition: none; }
    .reduced .tl-col-in { transform: none !important; }
    .tl-pop { animation: tl-pop .32s cubic-bezier(.2,.9,.3,1); }
    @keyframes tl-pop { from { opacity: 0; transform: translateY(4px); } }
    .tl-fade { animation: tl-fade .2s ease-out; }
    @keyframes tl-fade { from { opacity: 0; } }

    /* ToolCallView */
    .tl-card { position: relative; border-radius: 10px; background: var(--sy-raised); overflow: hidden; font-size: var(--fs-callout); }
    .tl-card::after { content: ''; position: absolute; inset: 0; border-radius: 10px; border: 1px solid transparent; pointer-events: none;
      transition: border-color .32s cubic-bezier(.2,.9,.3,1); }
    .tl-card.err::after { border-color: color-mix(in srgb, var(--sy-red) 50%, transparent); }
    .tl-card.denied::after { border-color: color-mix(in srgb, var(--sy-amber) 50%, transparent); }
    .tl-card.pending::after { border-width: 1.5px; border-color: transparent; }
    .tl-ch { display: flex; align-items: center; gap: 6px; }
    .tl-cbtn { flex: 1 1 auto; min-width: 0; display: flex; align-items: center; gap: 8px; padding: 7px 10px; }
    .tl-cbtn.stopgap { padding-right: 0; }
    .tl-ch > .tl-stop { margin-right: 8px; }
    .tl-cicon { flex: none; width: 16px; display: inline-flex; justify-content: center; color: var(--sy-muted); }
    .tl-ctitle { flex: none; font-weight: 600; color: var(--sy-text); white-space: nowrap; }
    .tl-csum { color: color-mix(in srgb, var(--sy-text) 72%, transparent); }
    .tl-cbtn > .tl-spacer { min-width: 4px; }
    .tl-card.open .tl-ch .tl-chev { transform: rotate(180deg); }
    .tl-sep { height: 1px; background: var(--sy-line); }
    .tl-cpad { padding: 10px; }
    .tl-perm { padding: 10px; }

    /* ToolRowView */
    .tl-rh { display: flex; align-items: center; gap: 6px; }
    .tl-row.framed > .tl-rh { padding: 7px 10px; }
    .tl-rbtn { flex: 1 1 auto; min-width: 0; display: flex; align-items: center; gap: 7px; font-size: var(--fs-callout); }
    .tl-ricon { flex: none; width: 14px; display: inline-flex; justify-content: center; font-size: var(--fs-caption); }
    .tl-rtitle { color: color-mix(in srgb, var(--sy-text) 86%, transparent); }
    .tl-rtitle.run { color: var(--sy-text); }
    .tl-hint { flex: 0 1000 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: pre;
      font-family: var(--mono); font-size: calc(11.5px * var(--zoom)); color: var(--sy-muted); }
    .tl-task { flex: none; white-space: nowrap; font-size: var(--fs-caption); color: var(--sy-muted); }
    .tl-row.open > .tl-rh .tl-chev { transform: rotate(90deg); }
    .tl-row.framed > .tl-col > .tl-col-in > .tl-rpad { padding: 0 10px 10px; }
    .tl-row:not(.framed) > .tl-col > .tl-col-in > .tl-rpad { padding-top: 6px; }
    .tl-rpad.task { display: flex; flex-direction: column; gap: 8px; }
    .tl-rpad.task > :empty { display: none; }
    .tl-rows { position: relative; border-radius: 10px; }
    .tl-rows::after { content: ''; position: absolute; inset: 0; border-radius: inherit; border: 1px solid var(--sy-line); pointer-events: none; }
    .tl-rows > * + * { border-top: 1px solid var(--sy-line); }
    .tl-kids { border-radius: 8px; }

    /* ThinkingStepRow */
    .tl-tbtn { width: 100%; box-sizing: border-box; display: flex; align-items: center; gap: 6px; padding: 7px 10px;
      font-size: var(--fs-callout); color: var(--sy-dim); }
    .tl-row.open > .tl-tbtn .tl-chev { transform: rotate(90deg); }
    .tl-ttext { padding: 0 10px 10px; font-size: var(--fs-callout); color: var(--sy-muted); white-space: pre-wrap; overflow-wrap: anywhere; }

    /* ToolGroupView */
    .tl-g.multi { display: flex; flex-direction: column; align-items: flex-start; }
    .tl-g.multi > .tl-col { align-self: stretch; }
    .tl-gh { position: relative; display: inline-flex; align-items: center; gap: 6px; max-width: 100%; box-sizing: border-box;
      padding: 5px 10px; border-radius: 999px; font-size: var(--fs-callout);
      background: color-mix(in srgb, var(--sy-text) 4%, transparent); }
    .tl-gh::after { content: ''; position: absolute; inset: 0; border-radius: inherit; border: 1px solid var(--sy-line); pointer-events: none; }
    .tl-dots { flex: none; display: inline-flex; gap: 4px; font-size: var(--fs-caption2); }
    .tl-glabel { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--sy-muted); }
    .tl-gactive { color: var(--sy-text); }
    .tl-failed { flex: none; white-space: nowrap; color: var(--sy-red); }
    .tl-g.open > .tl-gh .tl-chev { transform: rotate(90deg); }
    .tl-gpad { padding-top: 6px; }

    /* ToolImageStrip / ChatThumb */
    .tl-strip { display: flex; flex-wrap: wrap; gap: 6px; }
    .tl-strip:empty { display: none; }
    .tl-g.multi > .tl-strip { margin-top: 6px; }
    .tl-g.single > .tl-strip { margin-top: 8px; }
    .tl-thumb { position: relative; flex: none; height: 80px; width: 80px; border-radius: 8px; overflow: hidden;
      display: inline-flex; align-items: center; justify-content: center;
      background: color-mix(in srgb, var(--sy-text) 6%, transparent); color: var(--sy-dim);
      transition: box-shadow .22s cubic-bezier(.2,.8,.2,1); }
    .tl-thumb::after { content: ''; position: absolute; inset: 0; border-radius: inherit; border: 1px solid var(--sy-line); pointer-events: none;
      transition: border-color .22s cubic-bezier(.2,.8,.2,1); }
    .tl-thumb:hover { box-shadow: 0 2px 6px rgba(0,0,0,.12); }
    .tl-thumb:hover::after { border-color: var(--sy-line-strong); }
    .tl-thumb img { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover; opacity: 0; }
    .tl-thumb.loaded img { opacity: 1; }
    .tl-thumb .tl-ph { display: none; }
    .tl-thumb.failed .tl-ph { display: inline-flex; }
    .tl-thumb .tl-spin { width: 12px; height: 12px; border-radius: 50%; border: 2px solid color-mix(in srgb, var(--sy-text) 18%, transparent);
      border-top-color: var(--sy-muted); animation: tl-spin .8s linear infinite; }
    .tl-thumb.loaded .tl-spin, .tl-thumb.failed .tl-spin { display: none; }
    @keyframes tl-spin { to { transform: rotate(360deg); } }

    /* ToolDetails */
    .tl-det { display: flex; flex-direction: column; gap: 8px; align-items: stretch; font-size: var(--fs-callout); line-height: 1.25; }
    .tl-file { display: flex; align-items: center; gap: 8px; }
    .tl-path { font-family: var(--mono); font-size: var(--fs-caption); color: var(--sy-muted); min-width: 0; overflow-wrap: anywhere; }
    .tl-link { color: var(--sy-link); font-size: var(--fs-caption); flex: none; }
    .tl-out { display: flex; flex-direction: column; gap: 4px; }
    .tl-otitle { font-size: var(--fs-caption); font-weight: 600; color: var(--sy-muted); }
    .tl-q { font-weight: 500; }
    .tl-note { color: var(--sy-muted); white-space: pre-wrap; overflow-wrap: anywhere; }
    .tl-mdb { font-size: var(--fs-callout); color: var(--sy-muted); }

    /* MonoOutputText */
    .tl-mono { position: relative; border-radius: 8px; overflow: hidden; background: color-mix(in srgb, var(--sy-text) 4.5%, transparent); }
    .tl-mono::after { content: ''; position: absolute; inset: 0; border-radius: inherit; border: 1px solid var(--sy-line); pointer-events: none; }
    .tl-mono pre { margin: 0; box-sizing: border-box; padding: 8px; overflow: auto; white-space: pre; max-height: var(--mh);
      font-family: var(--mono); font-size: calc(var(--ms) * 1px * var(--zoom)); line-height: 1.22; color: var(--sy-text);
      -webkit-user-select: text; user-select: text; }
    .tl-mono.muted pre { color: var(--sy-muted); }

    /* InlineDiff / DiffLineView */
    .tl-diff { position: relative; display: flex; flex-direction: column; align-items: stretch; border-radius: 10px; overflow: hidden;
      background: var(--sy-sunken); font-family: var(--mono); font-size: calc(12px * var(--zoom)); line-height: 1.25; }
    .tl-diff::after { content: ''; position: absolute; inset: 0; border-radius: inherit; border: 1px solid var(--sy-line); pointer-events: none; }
    .tl-dl { display: flex; align-items: stretch; }
    .tl-dl > .bar { flex: none; width: 3px; }
    .tl-dl.a > .bar { background: var(--sy-green); }
    .tl-dl.d > .bar { background: var(--sy-red); }
    .tl-dl.a { background: var(--sy-add-bg); }
    .tl-dl.d { background: var(--sy-del-bg); }
    .tl-dl > .gut { flex: none; width: calc(105px * var(--zoom)); text-align: right; white-space: pre; color: var(--sy-gutter); -webkit-user-select: none; user-select: none; }
    .tl-dl > .tx { flex: 1 1 auto; min-width: 0; padding-left: 6px; white-space: pre-wrap; overflow-wrap: anywhere; color: var(--sy-text); }
    .tl-dl.m > .tx { color: var(--sy-muted); }
    .tl-dl.h { display: block; padding: 3px 0 3px calc(104px * var(--zoom)); background: var(--sy-hunk-bg); color: var(--sy-muted); white-space: pre-wrap; }
    .tl-more { font-family: -apple-system, BlinkMacSystemFont, sans-serif; padding: 6px; align-self: flex-start; }

    /* TodoListView */
    .tl-todos { display: flex; flex-direction: column; gap: 4px; }
    .tl-todo { display: flex; align-items: center; gap: 8px; color: var(--sy-text); }
    .tl-todo > .tl-i { flex: none; color: var(--sy-dim); }
    .tl-todo.in_progress > .tl-i { color: var(--sy-text); }
    .tl-todo.completed > .tl-i { color: var(--sy-muted); }
    .tl-todo.completed > span:last-child { color: var(--sy-muted); text-decoration: line-through; }

    /* hoverTip bubble */
    .tl-tipb { position: fixed; z-index: 1000; max-width: 300px; box-sizing: border-box; padding: 8px 11px; border-radius: 9px;
      background: rgba(43,43,43,.98); color: rgba(255,255,255,.92); font-size: var(--fs-callout); line-height: 1.3;
      box-shadow: 0 0 0 1px rgba(255,255,255,.09) inset, 0 6px 18px rgba(0,0,0,.28); pointer-events: none;
      white-space: pre-wrap; overflow-wrap: anywhere; display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 5; overflow: hidden;
      opacity: 0; transition: opacity .12s linear; }
    .tl-tipb.on { opacity: 1; }
    """#

    // MARK: - JS

    static let js = #"""
    const esc = py.esc;
    const icon = (name, cls, weight) => '<span class="sf tl-i' + (cls ? ' ' + cls : '') + '" aria-hidden="true" style="--sf:url(pyres://sf/' +
      encodeURIComponent(name) + '?w=' + (weight || 'regular') + ')"></span>';
    const mk = (tag, cls) => { const n = document.createElement(tag); if (cls) n.className = cls; return n; };
    const one = s => String(s ?? '').replace(/\s*\n\s*/g, ' ');

    // WakeLoader: three arcs lifting in sequence.
    const WAKE_COLORS = ['rgb(56,189,248)', 'rgb(110,166,250)', 'rgb(167,139,250)'];
    const WAKE = '<svg class="tl-wake" viewBox="0 0 20 12" role="img" aria-label="Running">' + [2.4, 8.4, 14.4].map((x, i) =>
      '<path data-i="' + i + '" d="M' + (x - 3) + ' 7.44 Q' + x + ' 4.44 ' + (x + 3) + ' 7.44" stroke="' + WAKE_COLORS[i] + '"/>').join('') + '</svg>';
    // Keep every loader on one shared phase so re-rendering a header never restarts its animation.
    function syncWake(root) {
      const ps = root.querySelectorAll('.tl-wake path');
      if (!ps.length) return;
      const t = performance.now() % 625;
      for (const p of ps) p.style.animationDelay = (Number(p.dataset.i) * 137.5 - t) + 'ms';
    }

    function setHTML(node, html) {
      if (node._h === html) return false;
      node._h = html;
      node.innerHTML = html;
      syncWake(node);
      return true;
    }

    // Single-line text truncated in the middle (SwiftUI `.truncationMode(.middle)`): the tail stays.
    function mid(text, cls) {
      const t = one(text);
      const n = Math.min(Math.floor(t.length * 0.4), 28);
      if (t.length < 16 || n < 6) return '<span class="tl-mid ' + (cls || '') + '"><span class="a">' + esc(t) + '</span></span>';
      return '<span class="tl-mid ' + (cls || '') + '"><span class="a">' + esc(t.slice(0, t.length - n)) + '</span><span class="b">' + esc(t.slice(-n)) + '</span></span>';
    }
    const chev = (name, weight) => '<span class="tl-chev">' + icon(name, '', weight || 'semibold') + '</span>';
    const stat = s => s ? '<span class="tl-stat"><span class="p">+' + s[0] + '</span><span class="m">−' + s[1] + '</span></span>' : '';
    const stopBtn = (id, tip) => '<button class="tl-stop" data-tlact="stop" data-id="' + esc(id) + '" title="' + esc(tip) + '" aria-label="Stop">' + icon('stop.fill', '', 'bold') + '</button>';

    // Expand / collapse with a height + .reveal transition. `fill(inner)` runs only while open;
    // on close the old content stays for the animation, then is dropped.
    function makeCol() {
      const c = mk('div', 'tl-col');
      c.append(mk('div', 'tl-col-in'));
      return c;
    }
    function setOpen(c, open, fill) {
      const inner = c.firstChild;
      if (open) {
        clearTimeout(c._t);
        fill(inner);
        if (!c.classList.contains('open')) c.classList.add('open');
      } else if (c.classList.contains('open')) {
        c.classList.remove('open');
        clearTimeout(c._t);
        c._t = setTimeout(() => { if (!c.classList.contains('open')) { inner.textContent = ''; inner._h = undefined; } }, py.reduced ? 0 : 340);
      }
    }

    // Keyed children (by data-sid) so rows keep their DOM, state and animations across updates.
    function list(box, items, render) {
      const have = new Map();
      for (const c of box.children) have.set(c.dataset.sid, c);
      let prev = null;
      for (const it of items) {
        let n = have.get(it.sid);
        const fresh = !n;
        if (fresh) { n = mk('div'); n.dataset.sid = it.sid; }
        else have.delete(it.sid);
        render(n, it, fresh);
        const want = prev ? prev.nextSibling : box.firstChild;
        if (want !== n) box.insertBefore(n, want);
        prev = n;
      }
      for (const n of have.values()) n.remove();
    }

    // ToolDetails blocks
    function mono(text, size, max, muted) {
      return '<div class="tl-mono' + (muted ? ' muted' : '') + '" style="--ms:' + size + ';--mh:' + max + 'px"><pre>' + esc(text) + '</pre></div>';
    }
    function diff(b, id) {
      let s = '<div class="tl-diff">';
      for (const [k, g, t] of b.lines || []) {
        if (k === 'h') { s += '<div class="tl-dl h">' + esc(t) + '</div>'; continue; }
        const sign = k === 'a' ? '+' : k === 'd' ? '-' : k === 'c' ? ' ' : '';
        s += '<div class="tl-dl ' + k + '"><span class="bar"></span><span class="gut">' + esc(g) + '</span><span class="tx">' + esc(sign + t) + '</span></div>';
      }
      if (b.more) s += '<button class="tl-link tl-more" data-tlact="more" data-id="' + esc(id) + '">Show ' + b.more + ' more lines</button>';
      return s + '</div>';
    }
    function todos(items) {
      return '<div class="tl-todos">' + (items || []).map(it => {
        const st = it.s === 'completed' || it.s === 'in_progress' ? it.s : 'pending';
        const name = st === 'completed' ? 'checkmark.circle.fill' : st === 'in_progress' ? 'circle.dotted.circle' : 'circle';
        const label = st === 'completed' ? 'Completed' : st === 'in_progress' ? 'In progress' : 'Pending';
        return '<div class="tl-todo ' + st + '">' + icon(name).replace('aria-hidden="true"', 'role="img" aria-label="' + label + '"') + '<span>' + esc(it.text) + '</span></div>';
      }).join('') + '</div>';
    }
    function blocks(bs, id) {
      return '<div class="tl-det">' + (bs || []).map(b => {
        switch (b.t) {
          case 'file': return '<div class="tl-file"><span class="tl-path">' + esc(b.rel) + '</span><span class="tl-spacer"></span>' +
            '<button class="tl-link" data-tlact="open" data-path="' + esc(b.path) + '">Open</button></div>';
          case 'diff': return diff(b, id);
          case 'mono': return mono(b.text, b.size || 11.5, b.max || 220, false);
          case 'out': return '<div class="tl-out">' + (b.title ? '<div class="tl-otitle">' + esc(b.title) + '</div>' : '') + mono(b.text, 11.5, 260, true) + '</div>';
          case 'todos': return todos(b.items);
          case 'md': return '<div class="tl-md-plan">' + py.md(b.text || '') + '</div>';
          case 'q': return '<div class="tl-q">' + esc(b.text) + '</div>';
          case 'note': return '<div class="tl-note">' + esc(b.text) + '</div>';
          default: return '';
        }
      }).join('') + '</div>';
    }

    // Status glyphs
    function cardStatus(d) {
      switch (d.status) {
        case 'running': return d.pending
          ? '<span class="tl-st pwait" role="img" aria-label="Waiting for permission">' + icon('hand.raised.fill') + '</span>'
          : WAKE;
        case 'done': return '<span class="tl-st done" role="img" aria-label="Done">' + icon('checkmark') + '</span>';
        case 'error': return '<span class="tl-st err" role="img" aria-label="Failed">' + icon('xmark.circle.fill') + '</span>';
        case 'denied': return '<span class="tl-st denied" role="img" aria-label="Denied">' + icon('nosign') + '</span>';
        default: return '';
      }
    }
    function rowGlyph(g) {
      switch (g) {
        case 'wake': return WAKE;
        case 'error': return '<span class="tl-st err" role="img" aria-label="Failed">' + icon('xmark.circle.fill') + '</span>';
        case 'denied': return '<span class="tl-st denied" role="img" aria-label="Denied">' + icon('nosign') + '</span>';
        default: return '';
      }
    }

    // ToolRowView
    function renderRow(n, d) {
      if (d.thinking) return renderThinking(n, d);
      if (!n._head) {
        n.textContent = '';
        n._head = mk('div', 'tl-rh');
        n._col = makeCol();
        n.append(n._head, n._col);
      }
      n.className = 'tl-row' + (d.framed ? ' framed' : '') + (d.expanded ? ' open' : '');
      let h = '<button class="tl-rbtn" data-tlact="toggle" data-key="' + esc(d.id) + '">' + rowGlyph(d.glyph) +
        '<span class="tl-ricon" style="color:var(--sy-' + d.tint + ')">' + icon(d.icon) + '</span>' +
        mid(d.title, 'tl-rtitle' + (d.running ? ' run' : ''));
      if (d.hint) h += '<span class="tl-hint">' + esc(d.hint) + '</span>';
      h += stat(d.stat);
      if (d.task) h += '<span class="tl-task">' + esc(d.task) + '</span>';
      h += chev('chevron.right') + '<span class="tl-spacer"></span></button>';
      if (d.stop) h += stopBtn(d.id, d.stop);
      setHTML(n._head, h);
      const b = n._head.firstChild;
      b.setAttribute('aria-expanded', d.expanded ? 'true' : 'false');
      if (!d.expanded && d.tip) b.dataset.tltip = d.tip; else delete b.dataset.tltip;
      setOpen(n._col, d.expanded, inner => {
        let pad = inner.firstChild;
        const task = !!d.kids;
        if (!pad || pad._task !== task) {
          inner.textContent = '';
          pad = mk('div', 'tl-rpad' + (task ? ' task' : ''));
          pad._task = task;
          if (task) { pad._kids = mk('div', 'tl-rows tl-kids'); pad._md = mk('div'); pad.append(pad._kids, pad._md); }
          inner.append(pad);
        }
        if (task) {
          list(pad._kids, d.kids, renderRow);
          setHTML(pad._md, d.md ? '<div class="tl-mdb">' + py.md(d.md) + '</div>' : '');
        } else {
          setHTML(pad, blocks(d.details, d.id));
        }
      });
    }

    // ThinkingStepRow
    function renderThinking(n, d) {
      if (!n._tbtn) {
        n.textContent = '';
        n._tbtn = mk('button', 'tl-tbtn');
        n._tbtn.dataset.tlact = 'toggle';
        n._tbtn.innerHTML = '<span>Thinking</span>' + chev('chevron.right') + '<span class="tl-spacer"></span>';
        n._col = makeCol();
        n.append(n._tbtn, n._col);
      }
      n._tbtn.dataset.key = d.key;
      n._tbtn.setAttribute('aria-expanded', d.expanded ? 'true' : 'false');
      n.className = 'tl-row framed' + (d.expanded ? ' open' : '');
      setOpen(n._col, d.expanded, inner => setHTML(inner, '<div class="tl-ttext">' + esc(d.text || '') + '</div>'));
    }

    // ToolImageStrip
    const thumbWidths = new Map();
    function strip(node, imgs, calls) {
      node._calls = calls || [];
      imgs = imgs || [];
      const key = imgs.map(i => i.id + '\u0001' + i.src).join('\n');
      if (node._k === key) return;
      const wasEmpty = !node._k;
      node._k = key;
      node.innerHTML = imgs.map((im, i) => {
        const w = thumbWidths.get(im.id);
        return '<button class="tl-thumb' + (w ? ' loaded' : '') + '" data-tlact="img" data-index="' + i + '" title="Open preview" aria-label="Image preview"' +
          (w ? ' style="width:' + w + 'px"' : '') + '><span class="tl-spin"></span><span class="tl-ph">' + icon('photo') + '</span>' +
          '<img alt="" decoding="async" src="' + esc(im.src) + '"></button>';
      }).join('');
      node.querySelectorAll('.tl-thumb').forEach((b, i) => {
        const img = b.querySelector('img');
        const id = imgs[i].id;
        const done = () => {
          if (!img.naturalHeight) return;
          const w = Math.round(Math.min(Math.max(80 * img.naturalWidth / img.naturalHeight, 48), 160));
          thumbWidths.set(id, w);
          b.style.width = w + 'px';
          b.classList.add('loaded');
        };
        if (img.complete && img.naturalHeight) done(); else img.addEventListener('load', done);
        img.addEventListener('error', () => b.classList.add('failed'));
      });
      if (wasEmpty && imgs.length && node.isConnected && !py.reduced) {
        node.classList.remove('tl-fade'); void node.offsetWidth; node.classList.add('tl-fade');
      }
    }

    // ToolCallView (single tool card)
    py.renderers.tool = (el, d, entry) => {
      let card = el.firstChild;
      const fresh = !card || !card.classList || !card.classList.contains('tl-card');
      if (fresh) {
        el.textContent = '';
        card = mk('div', 'tl-card');
        card._head = mk('div', 'tl-ch');
        card._col = makeCol();
        card.append(card._head, card._col);
        el.append(card);
      }
      card.dataset.sid = d.sid;
      card.classList.toggle('open', !!d.expanded);
      card.classList.toggle('pending', !!d.pending);
      card.classList.toggle('err', !d.pending && d.status === 'error');
      card.classList.toggle('denied', !d.pending && d.status === 'denied');
      let h = '<button class="tl-cbtn' + (d.stop ? ' stopgap' : '') + '" data-tlact="card" data-id="' + esc(d.id) + '">' + cardStatus(d) +
        '<span class="tl-cicon">' + icon(d.icon) + '</span><span class="tl-ctitle">' + esc(d.title) + '</span>' + mid(d.summary, 'tl-csum') +
        '<span class="tl-spacer"></span>' + stat(d.stat) + chev('chevron.down', 'regular') + '</button>';
      if (d.stop) h += stopBtn(d.id, d.stop);
      setHTML(card._head, h);
      card._head.firstChild.setAttribute('aria-expanded', d.expanded ? 'true' : 'false');
      setOpen(card._col, d.expanded, inner => setHTML(inner, '<div class="tl-sep"></div><div class="tl-cpad">' + blocks(d.details, d.id) + '</div>'));
      if (d.permission) {
        if (!card._perm) {
          card._perm = mk('div', 'tl-perm');
          card._perm.append(mk('div', 'perm-slot'));
          card.append(card._perm);
          if (!fresh && !py.reduced) card._perm.classList.add('tl-pop');
        }
        if (typeof py.renderPermission === 'function') py.renderPermission(card._perm.firstChild, d.permission, entry.id);
      } else if (card._perm) {
        card._perm.remove();
        card._perm = null;
      }
    };

    // ToolGroupView
    py.renderers.tools = (el, d) => {
      const mode = d.single ? 'single' : 'multi';
      let g = el.firstChild;
      if (!g || g._mode !== mode) {
        el.textContent = '';
        g = mk('div', 'tl-g ' + mode);
        g._mode = mode;
        if (d.single) {
          g._one = mk('div');
          g._strip = mk('div', 'tl-strip');
          g.append(g._one, g._strip);
        } else {
          g._head = mk('button', 'tl-gh');
          g._head.dataset.tlact = 'group';
          g._strip = mk('div', 'tl-strip');
          g._col = makeCol();
          g.append(g._head, g._strip, g._col);
        }
        el.append(g);
      }
      g._calls = d.calls || [];
      if (d.single) {
        list(g._one, d.row ? [d.row] : [], renderRow);
        strip(g._strip, d.images, d.calls);
        return;
      }
      g.classList.toggle('open', !!d.expanded);
      g._head.dataset.id = d.id;
      g._head.setAttribute('aria-expanded', d.expanded ? 'true' : 'false');
      let h = d.running ? WAKE : '';
      h += '<span class="tl-dots">' + (d.dots || []).map(x => '<span style="display:inline-flex;color:var(--sy-' + x.tint + ')">' + icon(x.icon) + '</span>').join('') + '</span>';
      h += d.active != null ? mid(d.active, 'tl-gactive') : '<span class="tl-glabel">' + esc(d.label) + '</span>';
      if (d.failed) h += '<span class="tl-failed">· ' + d.failed + ' failed</span>';
      h += chev('chevron.right');
      setHTML(g._head, h);
      strip(g._strip, d.images, d.calls);
      setOpen(g._col, d.expanded, inner => {
        let box = inner.firstChild && inner.firstChild.firstChild;
        if (!box) {
          inner.textContent = '';
          const pad = mk('div', 'tl-gpad');
          box = mk('div', 'tl-rows');
          pad.append(box);
          inner.append(pad);
        }
        list(box, d.rows || [], renderRow);
      });
    };

    // Clicks
    document.addEventListener('click', e => {
      const b = e.target.closest && e.target.closest('[data-tlact]');
      if (!b) return;
      e.preventDefault();
      dismissTip();
      const ds = b.dataset;
      switch (ds.tlact) {
        case 'toggle': py.send('tools.toggle', { key: ds.key }); break;
        case 'group': { const g = b.closest('.tl-g'); py.send('tools.toggleGroup', { id: ds.id, calls: (g && g._calls) || [] }); break; }
        case 'card': py.send('tools.toggleCard', { id: ds.id }); break;
        case 'stop': e.stopPropagation(); py.send('tools.stop', { id: ds.id }); break;
        case 'more': py.send('tools.showAll', { id: ds.id }); break;
        case 'open': py.send('tools.openFile', { path: ds.path }); break;
        case 'img': { const s = b.closest('.tl-strip'); py.send('tools.openImage', { calls: (s && s._calls) || [], index: Number(ds.index) || 0 }); break; }
      }
    });

    // hoverTip: dark bubble after resting 1s on a row; any click, scroll or key hides it.
    let tipEl = null, tipTimer = 0, tipFor = null;
    // Dismiss without forgetting the hovered element, so it doesn't re-arm until the pointer leaves it.
    function dismissTip() {
      clearTimeout(tipTimer);
      if (tipEl) { tipEl.remove(); tipEl = null; }
    }
    function hideTip() { dismissTip(); tipFor = null; }
    function showTip(t) {
      const text = t.dataset.tltip;
      if (!t.isConnected || !text) return;
      tipEl = mk('div', 'tl-tipb');
      tipEl.textContent = text.trim();
      document.body.append(tipEl);
      const r = t.getBoundingClientRect(), w = tipEl.offsetWidth, h = tipEl.offsetHeight;
      let top = r.top - h - 6;
      if (top < 6) top = r.bottom + 6;
      const left = Math.min(Math.max(r.left, 6), window.innerWidth - w - 6);
      tipEl.style.top = top + 'px';
      tipEl.style.left = left + 'px';
      requestAnimationFrame(() => tipEl && tipEl.classList.add('on'));
    }
    document.addEventListener('mouseover', e => {
      const t = e.target.closest && e.target.closest('[data-tltip]');
      if (t === tipFor) return;
      hideTip();
      if (!t) return;
      tipFor = t;
      tipTimer = setTimeout(() => { if (tipFor === t) showTip(t); }, 1000);
    });
    document.addEventListener('mouseleave', hideTip);
    for (const ev of ['mousedown', 'keydown', 'wheel']) document.addEventListener(ev, dismissTip, { passive: true, capture: true });
    window.addEventListener('scroll', dismissTip, { passive: true });
    """#
}
