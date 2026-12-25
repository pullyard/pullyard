import AppKit
import Foundation

enum ConversationOrder {
    static let key = "conversation.newestFirst"

    static var newestFirst: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
}

enum ConversationHTML {
    static func esc(_ s: String) -> String {
        var r = ""
        r.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": r += "&amp;"
            case "<": r += "&lt;"
            case ">": r += "&gt;"
            case "\"": r += "&quot;"
            case "'": r += "&#39;"
            default: r.append(ch)
            }
        }
        return r
    }

    private static func avatar(_ url: String?, size: Int = 32) -> String {
        guard let url else { return "<div class=\"avatar ph\"></div>" }
        let sep = url.contains("?") ? "&" : "?"
        return "<img class=\"avatar\" src=\"\(esc(url))\(sep)s=\(size * 2)\" width=\"\(size)\" height=\"\(size)\">"
    }

    private static func time(_ d: Date?) -> String {
        guard let d else { return "" }
        let full = esc(Fmt.full.string(from: d))
        return "<span title=\"\(full)\" data-ts=\"\(Int(d.timeIntervalSince1970))\">\(full)</span>"
    }

    private static func body(_ html: String?) -> String {
        let h = (html ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return h.isEmpty ? "<div class=\"md\"><p class=\"empty\">\("No description provided")</p></div>" : "<div class=\"md\">\(h)</div>"
    }

    private static func commentBox(author: Actor?, date: Date?, html: String?, note: String, highlight: Bool, link: String? = nil, collapsible: Bool = true) -> String {
        let login = esc(author?.login ?? "ghost")
        let linkHTML = link.map { " · <a href=\"\(esc($0))\">\("link")</a>" } ?? ""
        return """
        <div class="item"\(collapsible ? botAttr(author) : "")>\(avatar(author?.avatarUrl))<div class="box\(highlight ? " mine" : "")">
        <div class="head"><b>\(login)</b><span>\(note)</span><span>·</span>\(time(date))\(linkHTML)</div>
        \(body(html))</div></div>
        """
    }

    static func botBar(_ count: Int, hidden: Bool) -> String {
        guard count > 0 else { return "" }
        let label = hidden ? "Show bots (\(count))" : "Hide bots (\(count))"
        let note = hidden ? "Comments from bots are collapsed to one line" : "Collapse comments from CodeRabbit, Copilot, CI and other bots"
        return "<div class=\"botbar\"><button class=\"ghost\" data-n=\"\(nonce)\" data-act=\"toggleBots\" data-id=\"\" title=\"\(note)\">\(label)</button></div>"
    }

    private static func botAttr(_ author: Actor?) -> String {
        ConversationBots.isBot(author) ? " data-bot" : ""
    }

    private static func event(_ icon: String, _ cls: String, actor: Actor?, text: String, date: Date?) -> String {
        let who = actor.map { "\(avatar($0.avatarUrl, size: 18))<b>\(esc($0.login))</b>" } ?? ""
        return "<div class=\"event\"><span class=\"ic \(cls)\">\(icon)</span>\(who)<span>\(text)</span><span class=\"t\">\(time(date))</span></div>"
    }

    private static func label(_ l: LabelInfo) -> String {
        "<span class=\"label\" style=\"background:#\(esc(l.color))38;border-color:#\(esc(l.color))\">\(esc(l.name))</span>"
    }

    private static func hunk(_ diffHunk: String?) -> String {
        guard let diffHunk else { return "" }
        var lines = diffHunk.components(separatedBy: "\n")
        if lines.first?.hasPrefix("@@") == true, lines.count > 1 { lines.removeFirst() }
        let tail = lines.suffix(6)
        let rows = tail.map { l -> String in
            let cls = l.hasPrefix("+") ? "a" : l.hasPrefix("-") ? "d" : ""
            return "<div class=\"\(cls)\">\(esc(l.isEmpty ? " " : l))</div>"
        }.joined()
        return "<div class=\"hunk\">\(rows)</div>"
    }

    static func thread(_ t: ReviewThread) -> String {
        let line = t.line ?? t.originalLine
        var tags = ""
        if t.isOutdated { tags += "<span class=\"pill\">\("outdated")</span>" }
        if t.isResolved { tags += "<span class=\"pill ok\">\("resolved")</span>" }
        let comments = t.comments.nodes.map { c in
            """
            <div class="tc">\(avatar(c.author?.avatarUrl, size: 20))<div class="tcb"><div class="meta"><b>\(esc(c.author?.login ?? "ghost"))</b> · \(time(c.createdAt))</div><div class="md">\(c.bodyHTML)</div></div></div>
            """
        }.joined()
        var actions = ""
        if t.viewerCanReply { actions += "<button data-n=\"\(nonce)\" data-act=\"reply\" data-id=\"\(esc(t.id))\">\("Reply")</button>" }
        if t.isResolved, t.viewerCanUnresolve { actions += "<button data-n=\"\(nonce)\" data-act=\"unresolve\" data-id=\"\(esc(t.id))\">\("Unresolve")</button>" }
        if !t.isResolved, t.viewerCanResolve { actions += "<button data-n=\"\(nonce)\" data-act=\"resolve\" data-id=\"\(esc(t.id))\">\("Resolve")</button>" }
        if !t.path.isEmpty { actions += "<button class=\"ghost\" data-n=\"\(nonce)\" data-act=\"file\" data-id=\"\(esc(t.path))\">\("View in files")</button>" }
        let title = t.path.isEmpty ? "Thread" : esc(t.path) + (line.map { "<span class=\"ln\">:\($0)</span>" } ?? "")
        return """
        <details class="thread"\(t.isResolved ? "" : " open data-unresolved")><summary class="th">\(title)\(tags)</summary>
        \(hunk(t.comments.nodes.first?.diffHunk))\(comments)<div class="actions">\(actions)</div></details>
        """
    }

    static func render(pr: PullRequestDetail, conflicts: ConflictState? = nil, repo: RepoRef? = nil, newestFirst: Bool = ConversationOrder.newestFirst, hideBots: Bool = ConversationBots.hidden) -> String {
        let authorLogin = pr.author?.login
        var out = commentBox(author: pr.author, date: pr.createdAt, html: pr.bodyHTML, note: "description", highlight: true, collapsible: false)
        out += botBar(ConversationBots.count(pr), hidden: hideBots)
        var byReview: [String: [ReviewThread]] = [:]
        for t in pr.reviewThreads.nodes {
            if let rid = t.comments.nodes.first?.pullRequestReview?.id { byReview[rid, default: []].append(t) }
        }
        var rendered = Set<String>()
        var truncated = ""
        if (pr.timelineItems.totalCount ?? 0) > pr.timelineItems.nodes.count {
            truncated = "<div class=\"event\"><span class=\"ic\">…</span><span>\("Showing the latest \(pr.timelineItems.nodes.count) of \(pr.timelineItems.totalCount ?? 0) events") — <a href=\"\(esc(pr.url))\">\("full history")</a></span></div>"
        }
        var items: [String] = []
        for item in pr.timelineItems.nodes {
            if item.typename == "PullRequestReview" {
                let threads = byReview[item.id ?? ""] ?? []
                threads.forEach { rendered.insert($0.id) }
                items.append(review(item, threads: threads, highlight: item.author?.login == authorLogin))
            } else {
                items.append(common(item, authorLogin: authorLogin, base: pr.baseRefName))
            }
        }
        let rest = pr.reviewThreads.nodes.filter { !rendered.contains($0.id) }
        let restHTML = rest.isEmpty ? "" : "<h3 class=\"sec\">\("Review threads")</h3>" + rest.map(thread).joined()
        let conflictHTML = conflicts.map { conflictBox($0, pr: pr, repo: repo) } ?? ""
        if newestFirst {
            out += latestAnchor + conflictHTML + items.reversed().joined() + restHTML + truncated
        } else {
            out += truncated + items.joined() + restHTML + conflictHTML
        }
        return page(out, hideBots: hideBots)
    }

    private static let latestAnchor = "<div id=\"py-latest\"></div>"

    private static func conflictBox(_ state: ConflictState, pr: PullRequestDetail, repo: RepoRef?) -> String {
        let base = "<code>\(esc(pr.baseRefName))</code>"
        var content: String
        switch state {
        case .checking:
            content = "<p class=\"note\">\("Checking which files conflict with") \(base)…</p>"
        case .files(let files) where files.isEmpty:
            content = "<p class=\"note\">\("No conflicts when merging locally — GitHub may still be updating its status.") <a class=\"act\" data-n=\"\(nonce)\" data-act=\"rescanConflicts\" data-id=\"\">\("Check again")</a></p>"
        case .files(let files):
            let rows = files.map { f in
                "<li data-n=\"\(nonce)\" data-act=\"file\" data-id=\"\(esc(f))\" title=\"\("View in files")\"><span class=\"fi\">⚠︎</span>\(esc(f))</li>"
            }.joined()
            content = "<p class=\"note\">\(plural(files.count, "file conflicts", "files conflict")) \("with") \(base):</p><ul class=\"cfiles\">\(rows)</ul>"
        case .noClone:
            let name = esc(repo?.full ?? "this repository")
            content = "<p class=\"note\">\("This branch has conflicts with") \(base). \("Link a local clone of") <b>\(name)</b> \("to see which files conflict.")</p><div class=\"actions\"><button data-n=\"\(nonce)\" data-act=\"chooseClone\" data-id=\"\">\("Choose local folder…")</button></div>"
        case .unavailable(let message):
            content = "<p class=\"note\">\("This branch has conflicts with") \(base). \(esc(message)) <a class=\"act\" data-n=\"\(nonce)\" data-act=\"rescanConflicts\" data-id=\"\">\("Try again")</a></p>"
        }
        let actions = "<div class=\"actions\"><button class=\"claude\" data-n=\"\(nonce)\" data-act=\"resolveConflicts\" data-id=\"\">\("Resolve conflicts with agent")</button><a href=\"\(esc(pr.url))/conflicts\">\("Resolve on GitHub")</a></div>"
        return """
        <div class="item conflict"><span class="cic">!</span><div class="box">
        <div class="head"><b>\("This branch has conflicts that must be resolved")</b></div>
        <div class="cbody">\(content)\(actions)</div></div></div>
        """
    }

    static func render(issue: IssueDetail, newestFirst: Bool = ConversationOrder.newestFirst, hideBots: Bool = ConversationBots.hidden) -> String {
        var out = commentBox(author: issue.author, date: issue.createdAt, html: issue.bodyHTML, note: "description", highlight: true, collapsible: false)
        let items = issue.timelineItems.nodes.map { common($0, authorLogin: issue.author?.login, base: "") }
        out += newestFirst ? latestAnchor + items.reversed().joined() : items.joined()
        return page(out, hideBots: hideBots)
    }

    private static func review(_ item: TimelineItem, threads: [ReviewThread], highlight: Bool) -> String {
        let hasBody = !(item.bodyHTML ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let (icon, cls, text): (String, String, String) = {
            switch item.state {
            case "APPROVED": return ("✓", "ok", "approved")
            case "CHANGES_REQUESTED": return ("±", "bad", "requested changes")
            case "DISMISSED": return ("✕", "", "review dismissed")
            case "PENDING": return ("…", "", "pending review")
            case "DISCUSSION": return ("💬", "", "started a thread")
            default: return ("💬", "", "reviewed")
            }
        }()
        if !hasBody && threads.isEmpty {
            if item.state == "COMMENTED" { return "" }
            return event(icon, cls, actor: item.author, text: text, date: item.createdAt)
        }
        let login = esc(item.author?.login ?? "ghost")
        let bodyHTML = hasBody ? "<div class=\"md\">\(item.bodyHTML ?? "")</div>" : ""
        return """
        <div class="item"\(botAttr(item.author))>\(avatar(item.author?.avatarUrl))<div class="box\(highlight ? " mine" : "")">
        <div class="head"><b>\(login)</b><span class="rv \(cls)">\(icon) \(text)</span><span>·</span>\(time(item.createdAt))</div>
        \(bodyHTML)\(threads.map(thread).joined())</div></div>
        """
    }

    private static func common(_ item: TimelineItem, authorLogin: String?, base: String) -> String {
        switch item.typename {
        case "IssueComment":
            return commentBox(author: item.author, date: item.createdAt, html: item.bodyHTML, note: "commented", highlight: item.author?.login == authorLogin)
        case "PullRequestCommit":
            guard let c = item.commit else { return "" }
            let who = c.author?.user?.login ?? c.author?.name ?? ""
            let actor = Actor(login: who, avatarUrl: c.author?.avatarUrl)
            return event("●", "", actor: actor, text: "commit" + " <code>\(esc(c.abbreviatedOid ?? ""))</code> \(esc(c.messageHeadline ?? ""))", date: c.committedDate)
        case "MergedEvent":
            return event("⇢", "merged", actor: item.actor, text: "merged" + "\(item.commit?.abbreviatedOid.map { " (<code>\(esc($0))</code>)" } ?? "") " + "into" + " <code>\(esc(item.mergeRefName ?? base))</code>", date: item.createdAt)
        case "ClosedEvent":
            return event("✕", "bad", actor: item.actor, text: "closed", date: item.createdAt)
        case "ReopenedEvent":
            return event("↺", "ok", actor: item.actor, text: "reopened", date: item.createdAt)
        case "HeadRefForcePushedEvent":
            return event("⤒", "", actor: item.actor, text: "force-pushed the branch", date: item.createdAt)
        case "HeadRefDeletedEvent":
            return event("⌫", "", actor: item.actor, text: "deleted the branch", date: item.createdAt)
        case "ReadyForReviewEvent":
            return event("◉", "ok", actor: item.actor, text: "marked as ready for review", date: item.createdAt)
        case "ConvertToDraftEvent":
            return event("◌", "", actor: item.actor, text: "converted to draft", date: item.createdAt)
        case "ReviewRequestedEvent":
            return event("👁", "", actor: item.actor, text: "requested review from" + " → <b>\(esc(item.requestedReviewer?.display ?? "?"))</b>", date: item.createdAt)
        case "LabeledEvent":
            guard let l = item.label else { return "" }
            return event("🏷", "", actor: item.actor, text: "label" + " \(label(l))", date: item.createdAt)
        case "RenamedTitleEvent":
            return event("✎", "", actor: item.actor, text: "title" + ": <s>\(esc(item.previousTitle ?? ""))</s> → \(esc(item.currentTitle ?? ""))", date: item.createdAt)
        case "SystemNote":
            return systemNote(item)
        case "CrossReferencedEvent":
            guard let s = item.source, let url = s.url else { return "" }
            let name = "\(s.repository?.nameWithOwner ?? "")#\(s.number ?? 0)"
            return event("↗", "", actor: item.actor, text: "mentioned in" + " <a href=\"\(esc(url))\">\(esc(name)) \(esc(s.title ?? ""))</a>", date: item.createdAt)
        default:
            return ""
        }
    }

    private static func systemNote(_ item: TimelineItem) -> String {
        let text = (item.body ?? "").components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        guard !text.isEmpty else { return "" }
        let lower = text.lowercased()
        let (icon, cls): (String, String) = {
            if lower.hasPrefix("unapproved") || lower.hasPrefix("closed") { return ("✕", "bad") }
            if lower.hasPrefix("approved") || lower.hasPrefix("reopened") || lower.contains("as **ready**") { return ("✓", "ok") }
            if lower.hasPrefix("merged") { return ("⇢", "merged") }
            if lower.hasPrefix("added") && lower.contains("commit") { return ("●", "") }
            if lower.contains("label") { return ("🏷", "") }
            if lower.contains("review") { return ("👁", "") }
            if lower.hasPrefix("mentioned") { return ("↗", "") }
            return ("•", "")
        }()
        return event(icon, cls, actor: item.actor, text: MarkdownHTML.inline(text), date: item.createdAt)
    }

    private static func page(_ content: String, hideBots: Bool = false) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">\(csp(scripts: true))<style>\(css)</style>
        <script nonce="\(nonce)">document.addEventListener("click",function(e){var el=e.target.closest("[data-act]");if(!el||el.getAttribute("data-n")!=="\(nonce)")return;e.preventDefault();window.webkit.messageHandlers.app.postMessage({type:el.dataset.act,id:el.dataset.id||""})});</script>
        </head><body\(hideBots ? " class=\"hide-bots\"" : "")><div class="tl">\(content)</div><script nonce="\(nonce)">\(timeScript)</script></body></html>
        """
    }

    private static let timeScript = """
    (function(){var f=new Intl.RelativeTimeFormat("en-US",{style:"short"});var u=[[3600,"minute",60],[86400,"hour",3600],[604800,"day",86400],[2629800,"week",604800],[31557600,"month",2629800],[Infinity,"year",31557600]];function rel(t){var s=t-Date.now()/1000,a=Math.abs(s);if(a<45)return "just now";for(var i=0;i<u.length;i++){if(a<u[i][0])return f.format(Math.round(s/u[i][2]),u[i][1]);}return "";}function run(){document.querySelectorAll("[data-ts]").forEach(function(el){el.textContent=rel(+el.getAttribute("data-ts"));});}window.__pyTimes=run;run();if(!window.__pyTimer){window.__pyTimer=setInterval(run,60000);}})();
    """

    static let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    static func csp(scripts: Bool) -> String {
        let script = scripts ? "'nonce-\(nonce)'" : "'none'"
        return "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src https: data:; media-src https:; font-src https: data:; style-src 'unsafe-inline'; script-src \(script); form-action 'none'; base-uri https://github.com/\">"
    }

    static var css: String {
        let base = Theme.isBrand ? brandVars + baseCSS + brandOverrides : systemVars + baseCSS
        return usesGlass ? base + glassOverrides : base
    }

    /// Glass on (and Reduce Transparency off): the page sits on the shell's content layer, so
    /// comments become the design's translucent cards instead of opaque slabs.
    static var usesGlass: Bool {
        Theme.usesGlass && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    /// Cards black @ .20 (dark) / text @ .04 (light), radius 13, 0.5pt ring white @ .08 /
    /// black @ .08; buttons are capsule pills. Flat fills only — no blur or shadows per item, so
    /// long conversations scroll smoothly.
    private static let glassOverrides = """
    :root{--card:rgba(20,23,31,.04);--border:rgba(0,0,0,.08);--sub:rgba(20,23,31,.035);--code:rgba(20,23,31,.04);--mine:rgba(31,111,235,.06);--pill:rgba(20,23,31,.06);--pillring:rgba(20,23,31,.08)}
    @media (prefers-color-scheme: dark){:root{--card:rgba(0,0,0,.20);--border:rgba(255,255,255,.08);--sub:rgba(255,255,255,.03);--code:rgba(0,0,0,.18);--mine:rgba(120,170,255,.07);--pill:rgba(0,0,0,.22);--pillring:rgba(255,255,255,.06)}}
    body{background:transparent;padding:16px 20px 32px}
    .box{border:.5px solid var(--border);border-radius:13px;background:var(--card)}
    .head{background:transparent;border-bottom:.5px solid var(--border);padding:8px 14px}
    .box.mine .head{background:var(--mine)}
    .md{padding:12px 16px}
    .md pre{background:var(--code);border:.5px solid var(--border);border-radius:10px}
    .thread{border:.5px solid var(--border);border-radius:11px;background:var(--sub)}
    .hunk{background:var(--code);border-top:.5px solid var(--border);border-bottom:.5px solid var(--border)}
    .tc{border-bottom:.5px solid var(--border)}
    .event .ic{background:var(--pill);border:.5px solid var(--pillring)}
    .event .ic.ok,.event .ic.bad,.event .ic.merged{border-color:transparent}
    .pill{background:var(--pill);border:.5px solid var(--pillring)}
    button{border-radius:999px;border:.5px solid var(--pillring);background:var(--pill);padding:3px 11px}
    button:hover{background:var(--pill);border-color:var(--muted)}
    button.ghost{background:transparent;border-color:transparent}
    button.claude{border-radius:8px;border-color:transparent}
    .cfiles{border:.5px solid var(--border);border-radius:10px}
    .cfiles li{border-top:.5px solid var(--border)}
    .cfiles li:first-child{border-top:0}
    .conflict .box{border-color:var(--red)}
    body.hide-bots .item[data-bot] .box{border-color:transparent;background:transparent}
    body.hide-bots .item[data-bot] .head{background:transparent;border-bottom:0}

    """

    private static let systemVars = """
    :root{--coral:#ff2d55;--fg:#1f2328;--muted:#59636e;--border:#d1d9e0;--sub:#f6f8fa;--card:transparent;--link:#0969da;--green:#1a7f37;--red:#d1242f;--purple:#8250df;--add:#dafbe1;--del:#ffebe9;--mine:#ddf4ff;--code:#fff;color-scheme:light dark}
    @media (prefers-color-scheme: dark){:root{--fg:#e6edf3;--muted:#9198a1;--border:#3d444d;--sub:#151b23;--link:#4493f8;--green:#3fb950;--red:#f85149;--purple:#ab7df8;--add:rgba(46,160,67,.18);--del:rgba(248,81,73,.18);--mine:rgba(56,139,253,.12);--code:transparent;--coral:#ff375f}}

    """

    private static let brandVars = """
    :root{--coral:#d8513f;--fg:#14171f;--muted:#4e5563;--border:rgba(20,23,31,.09);--sub:#f0f2f5;--card:#ffffff;--link:#1f6fa3;--green:#2e8a57;--red:#c2412f;--purple:#6a57c8;--add:rgba(46,138,87,.10);--del:rgba(194,65,47,.09);--mine:rgba(31,127,184,.05);--code:#f5f6f8;color-scheme:light dark}
    @media (prefers-color-scheme: dark){:root{--fg:#eceef2;--muted:#a3a8b4;--border:rgba(232,234,240,.08);--sub:#15171c;--card:#191c22;--link:#5bb8ec;--green:#5dbe8a;--red:#e8746a;--purple:#9c8fe0;--add:rgba(93,190,138,.10);--del:rgba(232,116,106,.10);--mine:rgba(91,184,236,.05);--code:#0e1014;--coral:#ee6f5f}}

    """

    private static let brandOverrides = """
    .box,.thread,.hunk,.event .ic,.pill,button,.md pre{border:0}
    .head{border-bottom:0}
    .pill{background:var(--sub)}
    button:hover{background:var(--border)}
    .tc{border-bottom:1px solid var(--border)}

    """

    private static let baseCSS = """
    *{box-sizing:border-box}
    body{font:13px/1.5 -apple-system,BlinkMacSystemFont,"Helvetica Neue",sans-serif;color:var(--fg);background:transparent;margin:0;padding:16px 20px 32px;-webkit-font-smoothing:antialiased}
    a{color:var(--link);text-decoration:none}a:hover{text-decoration:underline}
    .tl{max-width:1000px;margin:0 auto}
    .item{display:flex;gap:12px;margin:0 0 16px;align-items:flex-start}
    .avatar{border-radius:50%;flex:none}.avatar.ph{width:32px;height:32px;background:var(--border)}
    .box{flex:1;min-width:0;border:1px solid var(--border);border-radius:10px;overflow:hidden;background:var(--card)}
    .box{position:relative}
    .box.arrived::before{content:"";position:absolute;inset:0;border-left:3px solid #38bdf8;background:rgba(56,189,248,.10);pointer-events:none;opacity:0;animation:py-arrive 2.4s ease-out}
    @keyframes py-arrive{0%,50%{opacity:1}100%{opacity:0}}
    .head{padding:7px 12px;background:var(--sub);border-bottom:1px solid var(--border);color:var(--muted);display:flex;gap:6px;flex-wrap:wrap;align-items:center}
    .box.mine .head{background:var(--mine)}
    .head b{color:var(--fg)}
    .rv.ok{color:var(--green);font-weight:600}.rv.bad{color:var(--red);font-weight:600}
    .md{padding:10px 14px;overflow-x:auto;word-wrap:break-word}
    .md>:first-child{margin-top:0}.md>:last-child{margin-bottom:0}
    .md p,.md ul,.md ol,.md blockquote,.md pre,.md table,.md details{margin:0 0 10px}
    .md img{max-width:100%;border-radius:4px}
    .md pre{background:var(--code);border:1px solid var(--border);padding:10px 12px;border-radius:8px;overflow:auto;font-size:12px;line-height:1.45}
    code,pre,kbd{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
    .md :not(pre)>code,.event code{background:rgba(129,139,152,.16);padding:.1em .35em;border-radius:5px}
    .md blockquote{padding:0 1em;color:var(--muted);border-left:.25em solid var(--border)}
    .md table{border-collapse:collapse;display:block;overflow:auto;max-width:100%}.md td,.md th{border:1px solid var(--border);padding:4px 10px}
    .md h1,.md h2{border-bottom:1px solid var(--border);padding-bottom:.25em}.md h1{font-size:1.5em}.md h2{font-size:1.3em}.md h3{font-size:1.12em}
    .md h1,.md h2,.md h3,.md h4{margin:14px 0 8px}
    .md hr{border:0;border-top:1px solid var(--border)}
    .md ul.contains-task-list{list-style:none;padding-left:1.1em}
    .md summary{cursor:pointer}
    .md .user-mention,.md .team-mention{font-weight:600;color:var(--fg)}
    .md .pl-k,.md .pl-s1 .pl-k{color:#cf222e}.md .pl-s,.md .pl-pds{color:#0a3069}.md .pl-c{color:#6e7781}.md .pl-en,.md .pl-e{color:#8250df}.md .pl-c1,.md .pl-v{color:#0550ae}.md .pl-smi{color:inherit}
    @media (prefers-color-scheme: dark){.md .pl-k{color:#ff7b72}.md .pl-s,.md .pl-pds{color:#a5d6ff}.md .pl-c{color:#8b949e}.md .pl-en,.md .pl-e{color:#d2a8ff}.md .pl-c1,.md .pl-v{color:#79c0ff}}
    .md .blob-num,.md .blob-code{font:12px ui-monospace,monospace}
    .empty{color:var(--muted);font-style:italic}
    .event{display:flex;align-items:center;gap:7px;margin:0 0 12px 44px;color:var(--muted);font-size:12px;flex-wrap:wrap}
    .event b{color:var(--fg)}
    .event .ic{width:22px;height:22px;border-radius:50%;display:inline-flex;align-items:center;justify-content:center;background:var(--sub);border:1px solid var(--border);font-size:11px;flex:none;color:var(--fg)}
    .event .ic.ok{background:var(--green);color:#fff;border-color:transparent}.event .ic.bad{background:var(--red);color:#fff;border-color:transparent}.event .ic.merged{background:var(--purple);color:#fff;border-color:transparent}
    .event .t{margin-left:2px}
    .label{display:inline-block;padding:0 7px;border-radius:10px;border:1px solid;font-size:11px;font-weight:500;color:var(--fg)}
    .thread{margin:10px 12px;border:1px solid var(--border);border-radius:9px;overflow:hidden;background:var(--sub);scroll-margin-top:12px;transition:box-shadow .3s}
    .thread.focus{box-shadow:0 0 0 2px var(--link)}
    .thread>summary{padding:6px 10px;font:12px ui-monospace,monospace;cursor:pointer;display:flex;gap:8px;align-items:center;list-style:none}
    .thread>summary::-webkit-details-marker{display:none}
    .thread .ln{color:var(--muted);margin-left:-6px}
    .pill{font:11px -apple-system;padding:0 7px;border-radius:10px;border:1px solid var(--border);color:var(--muted)}.pill.ok{color:var(--green);border-color:var(--green)}
    .hunk{font:11.5px/1.5 ui-monospace,monospace;overflow:auto;border-top:1px solid var(--border);border-bottom:1px solid var(--border);background:var(--bg,transparent)}
    .hunk{background:var(--code)}
    .hunk div{padding:0 10px;white-space:pre}.hunk .a{background:var(--add)}.hunk .d{background:var(--del)}
    .tc{display:flex;gap:8px;padding:8px 10px;border-bottom:1px solid var(--border)}
    .tc .avatar{margin-top:2px}.tcb{min-width:0;flex:1}.tc .meta{color:var(--muted);font-size:12px}.tc .meta b{color:var(--fg)}
    .tc .md{padding:2px 0 0}
    .actions{padding:6px 10px;display:flex;gap:6px}
    button{font:12px -apple-system;padding:3px 10px;border-radius:7px;border:1px solid var(--border);background:var(--sub);color:var(--fg);cursor:pointer}
    button:hover{border-color:var(--muted)}button.ghost{background:transparent;color:var(--muted)}
    h3.sec{margin:24px 0 8px 44px;font-size:13px;color:var(--muted)}
    .conflict{margin-top:24px}
    .conflict .cic{width:32px;height:32px;border-radius:50%;flex:none;display:inline-flex;align-items:center;justify-content:center;background:var(--red);color:#fff;font-weight:700;font-size:15px}
    .conflict .box{border-color:var(--red)}
    .conflict .head{background:var(--del)}
    .cbody{padding:10px 14px}
    .cbody .note{margin:0 0 8px;color:var(--muted)}
    .cbody .note code{background:rgba(129,139,152,.16);padding:.1em .35em;border-radius:5px}
    .cbody .actions{padding:4px 0 0;align-items:center;gap:12px}
    .act{cursor:pointer}
    .cfiles{list-style:none;margin:0 0 8px;padding:0;border:1px solid var(--border);border-radius:8px;overflow:hidden}
    .cfiles li{font:12px ui-monospace,SFMono-Regular,Menlo,monospace;padding:5px 10px;cursor:pointer;display:flex;gap:8px;align-items:center;border-top:1px solid var(--border)}
    .cfiles li:first-child{border-top:0}
    .cfiles li:hover{background:var(--sub);color:var(--link)}
    .cfiles .fi{color:var(--red);font-size:11px}
    .botbar{margin:-6px 0 14px 44px}
    body.hide-bots .item[data-bot]{margin-bottom:8px;align-items:center}
    body.hide-bots .item[data-bot] .md,body.hide-bots .item[data-bot] .thread{display:none}
    body.hide-bots .item[data-bot] .avatar{width:20px;height:20px;margin:0 6px}
    body.hide-bots .item[data-bot] .box{border-color:transparent;background:transparent}
    body.hide-bots .item[data-bot] .head{background:transparent;border-bottom:0;padding:2px 0;font-size:12px}
    button.claude{background:var(--coral);border-color:transparent;color:#fff;font-weight:600;padding:4px 12px}
    button.claude:hover{filter:brightness(1.08);background:var(--coral)}
    .md .markdown-alert{--alert:var(--link);margin:0 0 10px;padding:8px 14px;border-left:.25em solid var(--alert);border-radius:0 8px 8px 0;background:color-mix(in srgb,var(--alert) 9%,transparent);color:inherit}
    .md .markdown-alert>:last-child{margin-bottom:0}
    .md .markdown-alert-title{display:flex;align-items:center;gap:8px;margin:0 0 4px;font-weight:600;color:var(--alert)}
    .md .markdown-alert-title svg{fill:currentColor;flex:none;margin:0}
    .md .markdown-alert-tip{--alert:var(--green)}.md .markdown-alert-important{--alert:var(--purple)}.md .markdown-alert-caution{--alert:var(--red)}
    .md .markdown-alert-warning{--alert:#9a6700}
    @media (prefers-color-scheme: dark){.md .markdown-alert-warning{--alert:#d29922}}
    """
}
