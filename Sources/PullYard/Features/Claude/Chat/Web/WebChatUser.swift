import AppKit
import SwiftUI

/// The user's messages: bubble, attached images, file mentions, message actions.
/// Web port of `UserBubble` (+ `LingeringHover`, `MessageActions`, `MessageActionButton`,
/// `BubbleImage`, `ChatFileChip`) as `ChatItemView` shows `.user`.
enum WebChatUser: WebChatModule {
    // MARK: Serialize

    @MainActor static func serialize(id: String, text: String, images: [ChatImage], ctx: WebChatContext) -> [String: Any] {
        let split = ChatFileMention.split(text, folder: ctx.folder)
        let shown = split.text
        let chat = ctx.chat
        let canEdit = !chat.busy && chat.sessionId?.isEmpty == false
        let imgs: [[String: Any]] = images.enumerated().map { index, img in
            ["i": index, "src": ctx.dataURL(img.data, mime: img.mediaType, key: "user-img-" + img.id.uuidString)]
        }
        let files: [[String: Any]] = split.files.map { url in
            ["name": chipName(url), "path": url.path, "icon": fileIcon(url, ctx: ctx)]
        }
        return [
            "id": id,
            "text": text,
            "shown": shown,
            "long": shown.split(separator: "\n").count > 12,
            "images": imgs,
            "files": files,
            "queued": chat.queuedIDs.contains(id),
            "canEdit": canEdit,
        ]
    }

    /// `ChatFileChip.name`: middle-truncated past 34 characters.
    private static func chipName(_ url: URL) -> String {
        let n = url.lastPathComponent
        guard n.count > 34 else { return n }
        return String(n.prefix(20)) + "…" + String(n.suffix(12))
    }

    /// The Finder icon for a file, rendered once per path at 16pt @2x.
    @MainActor private static func fileIcon(_ url: URL, ctx: WebChatContext) -> String {
        let key = "user-icon-" + url.path
        if !ctx.resources.has(key) {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            let px = 32
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                rep.size = NSSize(width: 16, height: 16)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                icon.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
                NSGraphicsContext.restoreGraphicsState()
                if let png = rep.representation(using: .png, properties: [:]) {
                    return ctx.dataURL(png, mime: "image/png", key: key)
                }
            }
        }
        return "pyres://data/" + (key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key)
    }

    // MARK: Actions

    @MainActor static func handle(_ action: String, payload: [String: Any], ctx: WebChatContext) {
        guard let id = payload["id"] as? String, let (text, images) = userItem(id, chat: ctx.chat) else { return }
        let chat = ctx.chat
        let folder = ctx.folder
        switch action {
        case "copy":
            copyToPasteboard(text)
        case "retry":
            edit(id: id, text: text, replacement: text, ctx: ctx)
        case "edit":
            guard let replacement = payload["text"] as? String else { return }
            edit(id: id, text: text, replacement: replacement, ctx: ctx)
        case "fork":
            edit(id: id, text: text, replacement: text, fork: true, ctx: ctx)
        case "sendNow":
            chat.sendNow(id)
        case "cancelQueued":
            guard let prompt = chat.cancelQueued(id), chat.draftText.isEmpty else { return }
            let split = ChatFileMention.split(prompt, folder: folder)
            chat.draftText = split.text
            for url in split.files where !chat.draftFiles.contains(url) { chat.draftFiles.append(url) }
        case "openImage":
            let index = payload["index"] as? Int ?? 0
            ChatPreviewItem.open(images.map(ChatPreviewItem.init(image:)), at: index)
        case "openFile":
            let files = ChatFileMention.split(text, folder: folder).files
            ChatQuickLook.shared.show(files, at: payload["index"] as? Int ?? 0)
        case "fileMenu":
            let files = ChatFileMention.split(text, folder: folder).files
            let index = payload["index"] as? Int ?? 0
            guard index >= 0, index < files.count else { return }
            let url = files[index]
            // `ChatFileChip.contextMenu`, popped after the script message returns.
            DispatchQueue.main.async {
                WebChatUserMenu.pop([
                    ("Quick Look", { ChatQuickLook.shared.show(files, at: index) }),
                    ("Open", { NSWorkspace.shared.open(url) }),
                    ("Reveal in Finder", { NSWorkspace.shared.activateFileViewerSelecting([url]) }),
                ])
            }
        default:
            break
        }
    }

    @MainActor private static func userItem(_ id: String, chat: ChatSession) -> (String, [ChatImage])? {
        for item in chat.items {
            if case .user(let uid, let text, let images) = item, uid == id { return (text, images) }
        }
        return nil
    }

    /// Same as `ChatItemView.edit`.
    @MainActor private static func edit(id: String, text: String, replacement: String, fork: Bool = false, ctx: WebChatContext) {
        let chat = ctx.chat
        let canEdit = !chat.busy && chat.sessionId?.isEmpty == false
        guard canEdit,
              let tab = ctx.app.claude.tabs.first(where: { $0.chat === chat }),
              let index = chat.items.firstIndex(where: { if case .user(let uid, _, _) = $0 { return uid == id } else { return false } }) else {
            if !fork { chat.draftRequest = replacement }
            return
        }
        let later = chat.items[(index + 1)...].filter {
            if case .user(_, let t, _) = $0 { return t == text }
            return false
        }.count
        let images: [ChatImage]
        if case .user(_, _, let attached) = chat.items[index] { images = attached } else { images = [] }
        let touchedFiles = chat.items[(index + 1)...].contains {
            if case .tool(let call) = $0 { return ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(call.name) }
            return false
        }
        ctx.app.claude.rewind(tab, to: text, occurrenceFromEnd: later, replacement: replacement, images: images, filesChanged: touchedFiles, keepOriginal: fork)
    }

    // MARK: CSS

    static let css = #"""
    .uw { display: flex; flex-direction: column; align-items: flex-end; gap: 4px; }
    .uw .u-row { display: flex; justify-content: flex-end; width: 100%; padding-left: 80px; box-sizing: border-box; }
    .uw .u-bubble { position: relative; display: flex; flex-direction: column; align-items: flex-start; gap: 8px; min-width: 0; max-width: 100%;
      padding: 10px 14px; box-sizing: border-box; border-radius: 18px 18px 6px 18px;
      background: linear-gradient(to bottom right, color-mix(in srgb, var(--sy-agent-accent) 16%, transparent), color-mix(in srgb, var(--sy-agent-accent) 9%, transparent));
      box-shadow: inset 0 0 0 1px color-mix(in srgb, var(--sy-agent-accent) 24%, transparent);
      transition: opacity .2s ease-out; }
    .uw.queued .u-bubble { opacity: .6; }
    .uw .u-flow { display: flex; flex-wrap: wrap; gap: 6px; }

    .uw .u-img { display: block; width: 64px; height: 64px; padding: 0; border: 0; background: none; border-radius: 8px; overflow: hidden;
      position: relative; cursor: default; }
    .uw .u-img img { display: block; width: 64px; height: 64px; object-fit: cover; }
    .uw .u-img::after { content: ''; position: absolute; inset: 0; border-radius: 8px; box-shadow: inset 0 0 0 1px var(--sy-line-strong);
      opacity: 0; transition: opacity .22s cubic-bezier(.2,.9,.3,1); pointer-events: none; }
    .uw .u-img:hover::after { opacity: 1; }

    .uw .u-chip { display: flex; align-items: center; gap: 6px; padding: 5px 9px; border: 0; border-radius: 8px; max-width: 100%; box-sizing: border-box;
      background: color-mix(in srgb, var(--sy-text) 5%, transparent); box-shadow: inset 0 0 0 1px var(--sy-line);
      transition: background-color .22s cubic-bezier(.2,.9,.3,1), box-shadow .22s cubic-bezier(.2,.9,.3,1); cursor: default; }
    .uw .u-chip:hover { background: color-mix(in srgb, var(--sy-text) 8%, transparent); box-shadow: inset 0 0 0 1px var(--sy-line-strong); }
    .uw .u-chip img { width: 16px; height: 16px; flex: none; }
    .uw .u-chip span { font-size: var(--fs-callout); color: var(--sy-text); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }

    .uw .u-text { color: var(--sy-text); line-height: 1.22; white-space: pre-wrap; overflow-wrap: anywhere; -webkit-user-select: text; cursor: text; max-width: 100%; }
    .uw .u-text.clamped { display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 12; overflow: hidden; }
    .uw .u-link { padding: 0; border: 0; background: none; color: var(--sy-link); font-size: var(--fs-caption); cursor: default; }
    .uw .u-link:hover { text-decoration: none; }
    .uw .u-link:active { opacity: .7; }

    .uw .u-acts { display: flex; gap: 2px; height: 20px; opacity: 0; transform: translateY(-3px);
      transition: opacity .2s ease-out, transform .2s ease-out; pointer-events: none; }
    .reduced .uw .u-acts { transform: none; }
    .uw .u-acts.on { opacity: 1; transform: none; pointer-events: auto; }
    .uw .u-act { display: flex; align-items: center; justify-content: center; width: 22px; height: 20px; padding: 0; border: 0; border-radius: 5px;
      background: transparent; color: var(--sy-muted); cursor: default; }
    .uw .u-act:hover { color: var(--sy-text); background: color-mix(in srgb, var(--sy-text) 8%, transparent); }
    .uw .u-act .sf { width: calc(var(--fs-caption) * 1.05); height: calc(var(--fs-caption) * 1.05); }

    .uw .u-queued { display: flex; align-items: center; gap: 6px; height: 20px; font-size: var(--fs-caption); }
    .uw .u-queued .u-ql { display: flex; align-items: center; gap: 4px; color: var(--sy-muted); }
    .uw .u-queued .u-ql .sf { width: var(--fs-caption); height: var(--fs-caption); }
    .uw .u-queued .u-link.strong { font-weight: 600; }

    .uw .u-editor { display: flex; flex-direction: column; align-items: flex-end; gap: 8px; width: 100%; padding-left: 60px; box-sizing: border-box; }
    .uw.ed-in .u-editor { animation: u-fade .22s cubic-bezier(.2,.9,.3,1); }
    @keyframes u-fade { from { opacity: 0; } to { opacity: 1; } }
    .uw .u-field { display: block; width: 100%; box-sizing: border-box; resize: none; margin: 0; padding: 10px 14px; border: 0; outline: none;
      font: inherit; font-size: var(--fs-body); line-height: 1.22; color: var(--sy-text); background: var(--sy-raised); border-radius: 16px;
      box-shadow: inset 0 0 0 1.5px color-mix(in srgb, var(--sy-agent-accent) 35%, transparent); overflow-y: hidden; }
    .uw .u-field:focus { box-shadow: inset 0 0 0 1.5px color-mix(in srgb, var(--sy-agent-accent) 70%, transparent); }
    .uw .u-ebtns { display: flex; gap: 8px; }
    .uw .u-btn { font-size: 13px; line-height: 1; padding: 0 10px; height: 22px; border: 0; border-radius: 6px;
      background: var(--sy-raised); color: var(--sy-text); cursor: default;
      box-shadow: 0 0 0 .5px color-mix(in srgb, var(--sy-text) 18%, transparent), 0 .5px 1.5px color-mix(in srgb, #000 15%, transparent); }
    .uw .u-btn:active { filter: brightness(.94); }
    .uw .u-btn.prim { background: var(--sy-agent-fill); color: #fff; box-shadow: 0 .5px 1.5px color-mix(in srgb, #000 20%, transparent); }
    .uw .u-btn:disabled { opacity: .45; filter: none; }
    """#

    // MARK: JS

    static let js = #"""
    const esc = s => py.esc(s);

    function setHover(el, st, inside) {
      clearTimeout(st.hideT);
      if (inside) { st.hover = true; syncActs(el, st); }
      else st.hideT = setTimeout(() => { st.hover = false; syncActs(el, st); }, 600);
    }

    function syncActs(el, st) {
      const a = el.querySelector('.u-acts');
      if (a) a.classList.toggle('on', !!st.hover && !!(st.d && st.d.text));
    }

    function actBtn(act, icon, help) {
      return '<button class="u-act" data-act="' + act + '" data-icon="' + icon + '" title="' + esc(help) + '" aria-label="' + esc(help) + '">' +
        py.sf(icon, 12) + '</button>';
    }

    function bubbleHTML(d, st) {
      let h = '<div class="u-row"><div class="u-bubble">';
      if (d.images && d.images.length) {
        h += '<div class="u-flow">';
        for (const im of d.images) {
          h += '<button class="u-img" data-img="' + im.i + '" title="Open preview" aria-label="Open attached image">' +
            '<img src="' + esc(im.src) + '" draggable="false" onerror="this.parentNode.style.display=\'none\'"></button>';
        }
        h += '</div>';
      }
      if (d.files && d.files.length) {
        h += '<div class="u-flow">';
        d.files.forEach((f, i) => {
          h += '<button class="u-chip" data-file="' + i + '" title="' + esc(f.path) + '" aria-label="Open ' + esc(f.path.split('/').pop()) + '">' +
            '<img src="' + esc(f.icon) + '" draggable="false"><span>' + esc(f.name) + '</span></button>';
        });
        h += '</div>';
      }
      if (d.shown) {
        h += '<div class="u-text' + (st.expanded ? '' : ' clamped') + '">' + esc(d.shown) + '</div>';
        if (d.long) h += '<button class="u-link" data-act="toggle">' + (st.expanded ? 'Collapse' : 'Show all') + '</button>';
      }
      h += '</div></div>';
      if (d.queued) {
        h += '<div class="u-queued"><span class="u-ql">' + py.sf('clock', 11) + 'Queued — sends when Claude finishes</span>' +
          '<button class="u-link strong" data-act="sendNow" title="Hand this to Claude at its next step, without stopping the current turn">Send now</button>' +
          '<button class="u-link" data-act="cancelQueued" title="Remove from the queue and put the text back in the composer">Cancel</button></div>';
      } else {
        h += '<div class="u-acts">' + actBtn('copy', 'doc.on.doc', 'Copy');
        if (d.canEdit) {
          h += actBtn('retry', 'arrow.clockwise', 'Retry from this message') + actBtn('edit', 'pencil', 'Edit message') +
            actBtn('fork', 'arrow.triangle.branch', 'Fork into a new session from this message');
        }
        h += '</div>';
      }
      return h;
    }

    function canSend(st) {
      const t = (st.draft || '').trim();
      return t.length > 0 && t !== (st.d.text || '').trim();
    }

    // TextField(axis: .vertical).lineLimit(1...14): grows with its text, scrolls past 14 lines.
    function fitField(ta) {
      ta.style.height = 'auto';
      const cs = getComputedStyle(ta);
      const lh = parseFloat(cs.lineHeight) || 18;
      const pad = parseFloat(cs.paddingTop) + parseFloat(cs.paddingBottom);
      const max = lh * 14 + pad;
      const h = Math.min(ta.scrollHeight, max);
      ta.style.height = h + 'px';
      ta.style.overflowY = ta.scrollHeight > max + 1 ? 'auto' : 'hidden';
    }

    function editorHTML() {
      return '<div class="u-editor"><textarea class="u-field" rows="1" spellcheck="true"></textarea>' +
        '<div class="u-ebtns"><button class="u-btn" data-act="cancelEdit">Cancel</button>' +
        '<button class="u-btn prim" data-act="sendEdit" title="Send the edited message. Later messages are replaced; the original stays in the session history.">Send</button></div></div>';
    }

    function render(el, st) {
      const d = st.d;
      el.classList.toggle('queued', !!d.queued && !st.editing);
      if (st.editing) {
        if (!el.querySelector('.u-editor')) {
          el.innerHTML = editorHTML();
          const ta = el.querySelector('.u-field');
          ta.value = st.draft || '';
          el.classList.add('ed-in');
          setTimeout(() => el.classList.remove('ed-in'), 260);
          requestAnimationFrame(() => {
            fitField(ta); ta.focus();
            const n = ta.value.length; ta.setSelectionRange(n, n); ta.scrollTop = ta.scrollHeight;
            py.follow();
          });
        }
        const send = el.querySelector('[data-act="sendEdit"]');
        if (send) send.disabled = !canSend(st);
        return;
      }
      el.innerHTML = bubbleHTML(d, st);
      syncActs(el, st);
    }

    function finishEdit(el, st) {
      st.editing = false;
      render(el, st);
      py.follow();
    }

    function sendEdit(el, st) {
      if (!canSend(st) || !st.d.canEdit) return;
      const replacement = st.draft.trim();
      py.send('user.edit', { id: st.d.id, text: replacement });
      finishEdit(el, st);
    }

    // Animate the bubble's text height between clamped and expanded (Motion.quick).
    function toggleExpand(el, st) {
      const t = el.querySelector('.u-text');
      const from = t ? t.getBoundingClientRect().height : 0;
      st.expanded = !st.expanded;
      render(el, st);
      const nt = el.querySelector('.u-text');
      if (!nt || py.reduced) { py.follow(); return; }
      const to = nt.getBoundingClientRect().height;
      nt.style.overflow = 'hidden';
      nt.style.height = from + 'px';
      nt.getBoundingClientRect();
      nt.style.transition = 'height .22s cubic-bezier(.2,.9,.3,1)';
      nt.style.height = to + 'px';
      setTimeout(() => { nt.style.height = ''; nt.style.transition = ''; nt.style.overflow = ''; py.follow(); }, 240);
    }

    function init(el, st) {
      el.classList.add('uw');
      el.addEventListener('mouseenter', () => setHover(el, st, true));
      el.addEventListener('mouseleave', () => setHover(el, st, false));
      el.addEventListener('click', e => {
        const d = st.d;
        const img = e.target.closest('[data-img]');
        if (img) { py.send('user.openImage', { id: d.id, index: +img.dataset.img }); return; }
        const chip = e.target.closest('[data-file]');
        if (chip) { py.send('user.openFile', { id: d.id, index: +chip.dataset.file }); return; }
        const b = e.target.closest('[data-act]');
        if (!b) return;
        const act = b.dataset.act;
        switch (act) {
          case 'toggle': toggleExpand(el, st); break;
          case 'sendNow': case 'cancelQueued': py.send('user.' + act, { id: d.id }); break;
          case 'cancelEdit': finishEdit(el, st); break;
          case 'sendEdit': sendEdit(el, st); break;
          case 'edit':
            st.draft = d.text; st.editing = true; render(el, st); break;
          default: {
            py.send('user.' + act, { id: d.id });
            // MessageActionButton: copy flips to a checkmark for 1.2s.
            if (b.dataset.icon === 'doc.on.doc') {
              b.innerHTML = py.sf('checkmark', 12);
              clearTimeout(b._t);
              b._t = setTimeout(() => { b.innerHTML = py.sf('doc.on.doc', 12); }, 1200);
            }
          }
        }
      });
      el.addEventListener('contextmenu', e => {
        const chip = e.target.closest('[data-file]');
        if (!chip) return;
        e.preventDefault();
        py.send('user.fileMenu', { id: st.d.id, index: +chip.dataset.file });
      });
      el.addEventListener('input', e => {
        if (!e.target.classList.contains('u-field')) return;
        st.draft = e.target.value;
        fitField(e.target);
        const send = el.querySelector('[data-act="sendEdit"]');
        if (send) send.disabled = !canSend(st);
      });
      el.addEventListener('keydown', e => {
        if (!e.target.classList.contains('u-field')) return;
        if (e.key === 'Escape') { e.preventDefault(); finishEdit(el, st); }
        else if (e.key === 'Enter' && !e.shiftKey && !e.altKey && !e.isComposing) { e.preventDefault(); sendEdit(el, st); }
      });
    }

    py.renderers.user = (el, d, entry) => {
      const st = py.state(entry.id);
      if (el._uOwner !== st) { el._uOwner = st; el.innerHTML = ''; init(el, st); }
      const prev = st.json;
      st.d = d;
      const json = JSON.stringify(d);
      if (prev === json && el.firstChild) return;
      st.json = json;
      render(el, st);
    };
    """#
}

/// Pops an `NSMenu` of closures at the mouse (the web page's stand-in for SwiftUI `.contextMenu`).
@MainActor
private final class WebChatUserMenu: NSObject {
    private let actions: [() -> Void]

    private init(_ actions: [() -> Void]) { self.actions = actions }

    @objc private func run(_ sender: NSMenuItem) { actions[sender.tag]() }

    static func pop(_ items: [(String, () -> Void)]) {
        let target = WebChatUserMenu(items.map(\.1))
        let menu = NSMenu()
        for (i, item) in items.enumerated() {
            let mi = NSMenuItem(title: item.0, action: #selector(run(_:)), keyEquivalent: "")
            mi.target = target
            mi.tag = i
            menu.addItem(mi)
        }
        // Synchronous: `target` stays alive while the menu tracks.
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        withExtendedLifetime(target) {}
    }
}
