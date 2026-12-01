import AppKit
import SwiftUI

/// Assistant text (markdown) and thinking blocks. Also provides `py.md` for other modules.
///
/// Ports `AssistantText`, `ThinkingView`, `MarkdownView` / `ProseRenderer` / `CodeBlockView`
/// (ChatMarkdown.swift, ChatProse.swift) and `SyntaxHighlighter` to the web chat.
///
/// JS API added for other modules:
///   py.md(text, {streaming, muted, size}) -> HTML string (`<div class="md">…</div>`)
///   py.mdInto(el, text, opts)             patches `el` block by block (keeps selection in
///                                           unchanged blocks; use it for streaming text)
///   py.mdInline(text)                     inline markdown only (bold, code, links…) -> HTML
/// `size` is a CSS length for the base font (default `var(--fs-body)`), like `baseStyle`.
enum WebChatText: WebChatModule {
    @MainActor static func serializeText(_ t: ChatText, ctx: WebChatContext) -> [String: Any] {
        ["text": t.text, "final": t.finalized]
    }

    @MainActor static func serializeThinking(_ t: ChatText, ctx: WebChatContext) -> [String: Any] {
        ["text": t.text, "final": t.finalized]
    }

    @MainActor static func handle(_ action: String, payload: [String: Any], ctx: WebChatContext) {
        switch action {
        case "copy":
            // Message "Copy" action and code block "Copy" button.
            guard let s = payload["text"] as? String else { return }
            copyToPasteboard(s)
        case "link":
            // Same as `ProseTextView.clickedOnLink`: http/https/mailto open in the chosen browser.
            guard let s = payload["url"] as? String, let url = URL(string: s) else { return }
            LinkBrowser.open(url)
        default:
            break
        }
    }

    static let css = #"""
    .e.py-empty { display: none; }

    /* Markdown (MarkdownView + ProseRenderer) */
    .md {
      --b: var(--md-size, var(--fs-body));
      --ls: round(calc(var(--b) * .18), 1px);
      --g: round(calc(var(--b) * .62), 1px);
      --gh: round(calc(var(--g) * .6), 1px);
      --gl: round(calc(var(--g) * .4), 1px);
      --ind: round(calc(var(--b) * 1.3), 1px);
      font-size: var(--b); color: var(--sy-text); min-width: 0; overflow-wrap: break-word;
    }
    .md.md-muted { color: var(--sy-muted); }
    .md-p, .md-h, .md-li, .md-q { line-height: calc(1.193em + var(--ls)); white-space: pre-wrap; margin: 0; }
    .md > .mt-10 { margin-top: 10px; }
    .md > .mt-g { margin-top: var(--g); }
    .md > .mt-gh { margin-top: var(--gh); }
    .md > .mt-ggh { margin-top: calc(var(--g) + var(--gh)); }
    .md > .mt-hh { margin-top: calc(var(--gh) * 2); }
    .md-h { font-weight: 600; }
    .md-h1 { font-size: var(--fs-title2); font-weight: 700; }
    .md-h2 { font-size: var(--fs-title3); }
    .md-h3 { font-size: var(--fs-headline); }
    .md code { font-family: var(--mono); font-size: round(calc(1em * .92), .5px); font-weight: 400; font-style: normal;
      background: var(--sy-line-strong); }
    .md strong { font-weight: 700; }
    .md em { font-style: italic; }
    .md s { text-decoration: line-through; }
    .md a, .md a:hover { color: var(--sy-accent); text-decoration: none; cursor: pointer; }
    .md-li { display: flex; align-items: baseline; }
    .md-li + .md-li { margin-top: var(--gl); }
    .md-mk { flex: none; box-sizing: border-box; min-width: round(calc(var(--b) * 1.4), 1px); padding-right: 6px;
      color: var(--sy-dim); font-variant-numeric: tabular-nums; white-space: pre; }
    .md-lt { flex: 1; min-width: 0; }
    .md-q { border-left: 3px solid var(--sy-line-strong); padding-left: 10px; color: var(--sy-muted); }
    .md-hr { height: 1px; background: var(--sy-line); }

    /* Tables: Grid(h 14, v 4) padded 8 on a sunken card, scrolls sideways */
    .md-tbl { background: var(--sy-sunken); border-radius: 8px; overflow-x: auto; scrollbar-width: none; }
    .md-tbl::-webkit-scrollbar, .md-code-s::-webkit-scrollbar { display: none; }
    .md-tg { display: grid; column-gap: 14px; row-gap: 4px; padding: 8px; width: max-content; align-items: center;
      white-space: pre; line-height: 1.193; }
    .md-th { font-weight: 600; }
    .md-tl { grid-column: 1 / -1; height: 1px; background: var(--sy-line); }
    .md-tbl code { font-size: 1em; }

    /* Code blocks (CodeBlockView) */
    .md-code { position: relative; background: var(--sy-sunken); border-radius: 10px; overflow: hidden; }
    .md-code::after { content: ''; position: absolute; inset: 0; border-radius: 10px; border: 1px solid var(--sy-line);
      pointer-events: none; }
    .md-code-h { display: flex; align-items: center; gap: 6px; padding: 5px 10px; line-height: 1.193;
      background: color-mix(in srgb, var(--sy-text) 4%, transparent); box-shadow: inset 0 -1px 0 var(--sy-line);
      -webkit-user-select: none; user-select: none; }
    .md-dot { flex: none; width: 7px; height: 7px; border-radius: 50%;
      background: linear-gradient(135deg, var(--sy-violet), var(--sy-accent)); }
    .md-lang { font-family: var(--mono); font-size: var(--fs-caption); font-weight: 500; color: var(--sy-muted); }
    .md-sp { flex: 1; }
    .md-copy { display: inline-flex; align-items: center; gap: 4px; border: 0; background: none; padding: 0; margin: 0;
      font-size: var(--fs-caption); line-height: 1.193; color: var(--sy-muted); cursor: default; }
    .md-copy:active { opacity: .6; }
    .md-copy .sf { width: 1em !important; height: 1em !important; }
    .md-code-s { overflow-x: auto; scrollbar-width: none; }
    .md-code pre { margin: 0; padding: 10px; box-sizing: border-box; width: max-content; min-width: 100%;
      font-family: var(--mono); font-size: calc(12px * var(--zoom)); line-height: 1.2; white-space: pre; color: var(--sy-text); }
    .md-code .hk { color: var(--sy-coral); }
    .md-code .hn { color: var(--sy-violet); }
    .md-code .hs { color: var(--sy-green); }
    .md-code .hc { color: var(--sy-dim); }

    /* AssistantText + MessageActions (lingering hover: shows at once, hides 0.6s after leaving) */
    .py-acts { display: flex; gap: 2px; height: 20px; margin-top: 4px; opacity: 0; transform: translateY(-3px);
      transition: opacity .2s ease-out .6s, transform .2s ease-out .6s; }
    .py-txt:hover .py-acts { opacity: 1; transform: none; transition-delay: 0s; }
    .reduced .py-acts { transform: none; }
    .py-act { display: inline-flex; align-items: center; justify-content: center; width: 22px; height: 20px; padding: 0;
      margin: 0; border: 0; border-radius: 5px; background: transparent; color: var(--sy-muted); cursor: default;
      font-size: var(--fs-caption); }
    .py-act:hover { color: var(--sy-text); background: color-mix(in srgb, var(--sy-text) 8%, transparent); }
    .py-act .sf { width: 1em !important; height: 1em !important; }

    /* ThinkingView */
    .py-think-b { display: inline-flex; align-items: center; gap: 5px; border: 0; background: none; padding: 0; margin: 0;
      font-size: var(--fs-caption); line-height: 1.193; color: var(--sy-muted); cursor: default; -webkit-user-select: none; user-select: none; }
    .py-think-b .py-chev { width: var(--fs-caption2) !important; height: var(--fs-caption2) !important;
      transition: transform .3s cubic-bezier(.25,.8,.25,1); }
    .py-think.open .py-chev { transform: rotate(90deg); }
    .py-think-b .py-brain { width: 1.15em !important; height: 1em !important;
      color: color-mix(in srgb, var(--sy-violet) 80%, transparent); }
    .py-shimmer { background: linear-gradient(90deg, var(--sy-violet), var(--sy-accent));
      -webkit-background-clip: text; background-clip: text; color: transparent; -webkit-text-fill-color: transparent; }
    .py-think-x { display: grid; grid-template-rows: 0fr; transition: grid-template-rows .3s cubic-bezier(.25,.8,.25,1); }
    .py-think.open .py-think-x { grid-template-rows: 1fr; }
    .py-think-in { overflow: hidden; min-height: 0; }
    .py-think-t { margin-top: 6px; padding-left: 18px; font-size: var(--fs-callout); line-height: 1.193; color: var(--sy-muted);
      white-space: pre-wrap; overflow-wrap: break-word; opacity: 0; transform: translateY(-6px);
      transition: opacity .3s cubic-bezier(.25,.8,.25,1), transform .3s cubic-bezier(.25,.8,.25,1); }
    .py-think:not(.open) .py-think-t { visibility: hidden; transition: opacity .3s, transform .3s, visibility 0s .3s; }
    .py-think.open .py-think-t { opacity: 1; transform: none; }
    .reduced .py-think-x, .reduced .py-chev, .reduced .py-think-t { transition: none !important; }
    .reduced .py-think-t { transform: none; }
    """#

    static let js = #"""
    const esc = py.esc;
    const tr = s => s.replace(/^[ \t]+|[ \t]+$/g, '');

    // ---------- Block parser (mirrors MarkdownParser) ----------
    const blockCache = new Map();
    function remember(map, key, value, limit) {
      map.set(key, value);
      if (map.size > limit) map.delete(map.keys().next().value);
    }

    function parse(text, streaming) {
      const hit = blockCache.get(text);
      if (hit) return hit;
      if (!streaming) {
        const blocks = parseUncached(text);
        if (text.length < 200000) remember(blockCache, text, blocks, 500);
        return blocks;
      }
      const split = stableSplit(text);
      if (split < 0) return parseUncached(text);
      return parse(text.slice(0, split), false).concat(parseUncached(text.slice(split)));
    }

    // Index after the last blank line outside a fence: everything before it can no longer change.
    function stableSplit(text) {
      let fenced = false, split = -1, start = 0, prevBlank = false;
      const n = text.length;
      while (start < n) {
        let end = text.indexOf('\n', start);
        if (end < 0) end = n;
        const line = tr(text.slice(start, end));
        if (line.startsWith('```') || line.startsWith('~~~')) fenced = !fenced;
        const blank = line === '';
        if (blank && !fenced && !prevBlank && end < n) split = end + 1;
        prevBlank = blank;
        start = end < n ? end + 1 : n;
      }
      return split;
    }

    function listItem(raw) {
      let indent = 0;
      while (indent < raw.length && raw[indent] === ' ') indent++;
      const s = raw.slice(indent);
      for (const m of ['- ', '* ', '+ ']) {
        if (!s.startsWith(m)) continue;
        let text = s.slice(2), marker = '•';
        if (text.startsWith('[ ] ')) { marker = '☐'; text = text.slice(4); }
        if (text.startsWith('[x] ') || text.startsWith('[X] ')) { marker = '☑'; text = text.slice(4); }
        return { indent: indent >> 1, marker, text };
      }
      const dot = s.indexOf('.');
      if (dot > 0 && /^[0-9]+$/.test(s.slice(0, dot)) && s[dot + 1] === ' ') {
        return { indent: indent >> 1, marker: s.slice(0, dot + 1), text: s.slice(dot + 2) };
      }
      return null;
    }

    function parseUncached(text) {
      const blocks = [];
      const lines = text.split('\n');
      let i = 0, para = [], list = [];
      const flushPara = () => { if (para.length) { blocks.push({ k: 'p', s: para.join('\n') }); para = []; } };
      const flushList = () => { if (list.length) { blocks.push({ k: 'ul', items: list }); list = []; } };
      while (i < lines.length) {
        const raw = lines[i];
        const line = tr(raw);
        if (line.startsWith('```') || line.startsWith('~~~')) {
          flushPara(); flushList();
          const fence = line.slice(0, 3);
          const lang = tr(line.slice(3));
          const code = [];
          i++;
          while (i < lines.length && !tr(lines[i]).startsWith(fence)) { code.push(lines[i]); i++; }
          blocks.push({ k: 'code', lang, code: code.join('\n') });
          i++;
          continue;
        }
        if (line === '') { flushPara(); flushList(); i++; continue; }
        if (line[0] === '#') {
          let h = 0;
          while (h < line.length && line[h] === '#') h++;
          if (h < line.length && line[h] === ' ') {
            flushPara(); flushList();
            blocks.push({ k: 'h', level: Math.min(h, 4), s: tr(line.slice(h)) });
            i++;
            continue;
          }
        }
        if (line === '---' || line === '***' || line === '___') {
          flushPara(); flushList();
          blocks.push({ k: 'hr' });
          i++;
          continue;
        }
        if (line[0] === '>') {
          flushPara(); flushList();
          const q = [];
          while (i < lines.length && tr(lines[i])[0] === '>') { q.push(tr(tr(lines[i]).slice(1))); i++; }
          blocks.push({ k: 'q', s: q.join('\n') });
          continue;
        }
        if (line[0] === '|' && i + 1 < lines.length && lines[i + 1].includes('---')) {
          flushPara(); flushList();
          const rows = [];
          while (i < lines.length && tr(lines[i])[0] === '|') {
            const row = tr(lines[i]);
            if (row.replace(/\|/g, '').replace(/^[-: ]+|[-: ]+$/g, '') !== '') {
              rows.push(row.replace(/^\|+|\|+$/g, '').split('|').map(tr));
            }
            i++;
          }
          blocks.push({ k: 'tbl', rows });
          continue;
        }
        const item = listItem(raw);
        if (item) { flushPara(); list.push(item); i++; continue; }
        if (list.length && raw.startsWith('  ')) {
          const last = list.pop();
          list.push({ indent: last.indent, marker: last.marker, text: last.text + ' ' + line });
          i++;
          continue;
        }
        flushList();
        para.push(line);
        i++;
      }
      flushPara(); flushList();
      return blocks;
    }

    // ---------- Inline markdown (AttributedString .inlineOnlyPreservingWhitespace) ----------
    const ESCAPABLE = /[!-\/:-@\[-`{-~]/;
    const PUNCT = /[\p{P}\p{S}]/u;
    const ws = c => !c || /\s/.test(c);
    const punct = c => !!c && PUNCT.test(c);
    const AUTOLINK = /<([A-Za-z][A-Za-z0-9+.\-]{1,31}:[^\s<>]*)>/y;
    const EMAIL = /<([A-Za-z0-9.!#$%&'*+\/=?^_`{|}~\-]+@[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?)*)>/y;

    // `[label](dest "title")` starting after the `[` at `st`.
    function linkAt(s, st) {
      let depth = 1, i = st;
      for (; i < s.length; i++) {
        const c = s[i];
        if (c === '\\') { i++; continue; }
        if (c === '`') { let j = i; while (s[j] === '`') j++; const run = s.slice(i, j); const k = s.indexOf(run, j); if (k > 0) { i = k + run.length - 1; continue; } i = j - 1; continue; }
        if (c === '[') depth++;
        else if (c === ']' && --depth === 0) break;
      }
      if (depth !== 0 || s[i + 1] !== '(') return null;
      const close = i;
      let p = i + 2;
      while (s[p] === ' ' || s[p] === '\t' || s[p] === '\n') p++;
      let href = '';
      if (s[p] === '<') {
        const e = s.indexOf('>', p);
        if (e < 0) return null;
        href = s.slice(p + 1, e);
        p = e + 1;
      } else {
        let parens = 0;
        const from = p;
        for (; p < s.length; p++) {
          const c = s[p];
          if (c === '\\' && p + 1 < s.length) { p++; continue; }
          if (/\s/.test(c)) break;
          if (c === '(') parens++;
          else if (c === ')') { if (parens === 0) break; parens--; }
        }
        href = s.slice(from, p);
      }
      while (s[p] === ' ' || s[p] === '\t' || s[p] === '\n') p++;
      const q = s[p];
      if (q === '"' || q === "'" || q === '(') {
        const endQ = q === '(' ? ')' : q;
        const e = s.indexOf(endQ, p + 1);
        if (e < 0) return null;
        p = e + 1;
        while (s[p] === ' ' || s[p] === '\t' || s[p] === '\n') p++;
      }
      if (s[p] !== ')') return null;
      return { close, href: href.replace(/\\([!-\/:-@\[-`{-~])/g, '$1'), end: p + 1 };
    }

    function parseInline(s) {
      const nodes = [];
      let buf = '';
      const flush = () => { if (buf) { nodes.push({ t: 'x', v: buf }); buf = ''; } };
      const n = s.length;
      let i = 0;
      while (i < n) {
        const c = s[i];
        if (c === '\\' && i + 1 < n && ESCAPABLE.test(s[i + 1])) { buf += s[i + 1]; i += 2; continue; }
        if (c === '`') {
          let j = i;
          while (j < n && s[j] === '`') j++;
          const len = j - i;
          let k = j, close = -1;
          while (k < n) {
            if (s[k] === '`') {
              let m = k;
              while (m < n && s[m] === '`') m++;
              if (m - k === len) { close = k; break; }
              k = m;
            } else k++;
          }
          if (close < 0) { buf += s.slice(i, j); i = j; continue; }
          let code = s.slice(j, close);
          if (code.length >= 2 && code[0] === ' ' && code[code.length - 1] === ' ' && code.trim()) code = code.slice(1, -1);
          flush();
          nodes.push({ t: 'code', v: code });
          i = close + len;
          continue;
        }
        if (c === '<') {
          AUTOLINK.lastIndex = i; EMAIL.lastIndex = i;
          let m = AUTOLINK.exec(s), href = m && m[1];
          if (!m) { m = EMAIL.exec(s); href = m && ('mailto:' + m[1]); }
          if (m) { flush(); nodes.push({ t: 'a', href, kids: [{ t: 'x', v: m[1] }] }); i += m[0].length; continue; }
        }
        if (c === '[' || (c === '!' && s[i + 1] === '[')) {
          const img = c === '!';
          const st = i + (img ? 2 : 1);
          const r = linkAt(s, st);
          if (r) {
            flush();
            nodes.push({ t: img ? 'img' : 'a', href: r.href, kids: parseInline(s.slice(st, r.close)) });
            i = r.end;
            continue;
          }
          buf += c; i++;
          continue;
        }
        if (c === '*' || c === '_' || c === '~') {
          let j = i;
          while (j < n && s[j] === c) j++;
          const count = j - i;
          const prev = i > 0 ? s[i - 1] : '', next = j < n ? s[j] : '';
          const lf = !ws(next) && (!punct(next) || ws(prev) || punct(prev));
          const rf = !ws(prev) && (!punct(prev) || ws(next) || punct(next));
          let open = lf, close = rf;
          if (c === '_') { open = lf && (!rf || punct(prev)); close = rf && (!lf || punct(next)); }
          if (c === '~' && count > 2) { open = close = false; }
          flush();
          nodes.push({ t: 'd', ch: c, n: count, orig: count, open, close });
          i = j;
          continue;
        }
        buf += c; i++;
      }
      flush();
      emphasis(nodes);
      return nodes;
    }

    const textify = x => x.t === 'd' ? { t: 'x', v: x.ch.repeat(x.n) } : x;

    // CommonMark "process emphasis" over a flat node list.
    function emphasis(nodes) {
      let c = 0;
      while (c < nodes.length) {
        const cl = nodes[c];
        if (cl.t !== 'd' || !cl.close) { c++; continue; }
        let found = -1;
        for (let o = c - 1; o >= 0; o--) {
          const op = nodes[o];
          if (op.t !== 'd' || op.ch !== cl.ch || !op.open) continue;
          if (cl.ch === '~') { if (op.n === cl.n) { found = o; break; } continue; }
          if ((op.close || cl.open) && (op.orig + cl.orig) % 3 === 0 && !(op.orig % 3 === 0 && cl.orig % 3 === 0)) continue;
          found = o;
          break;
        }
        if (found < 0) { c++; continue; }
        const op = nodes[found];
        const use = cl.ch === '~' ? cl.n : (op.n >= 2 && cl.n >= 2 ? 2 : 1);
        const wrap = { t: cl.ch === '~' ? 'del' : use === 2 ? 'strong' : 'em', kids: nodes.slice(found + 1, c).map(textify) };
        op.n -= use; cl.n -= use;
        nodes.splice(found + 1, c - found - 1, wrap);
        c = found + 2;
        if (op.n === 0) { nodes.splice(found, 1); c--; }
        if (cl.n === 0) nodes.splice(c, 1);
      }
    }

    const SAFE = /^(https?|mailto):/i;
    function renderInline(nodes) {
      let h = '';
      for (const x of nodes) {
        switch (x.t) {
          case 'x': h += esc(x.v); break;
          case 'd': h += esc(x.ch.repeat(x.n)); break;
          case 'code': h += '<code>' + esc(x.v) + '</code>'; break;
          case 'strong': h += '<strong>' + renderInline(x.kids) + '</strong>'; break;
          case 'em': h += '<em>' + renderInline(x.kids) + '</em>'; break;
          case 'del': h += '<s>' + renderInline(x.kids) + '</s>'; break;
          case 'img': h += renderInline(x.kids); break;
          case 'a':
            h += '<a data-href="' + esc(x.href) + '"' + (SAFE.test(x.href) ? ' href="' + esc(x.href) + '"' : '') + '>' +
              renderInline(x.kids) + '</a>';
            break;
        }
      }
      return h;
    }

    const inlineCache = new Map();
    function inline(s) {
      const hit = inlineCache.get(s);
      if (hit !== undefined) return hit;
      const h = renderInline(parseInline(s));
      if (s.length < 20000) remember(inlineCache, s, h, 4000);
      return h;
    }

    // ---------- Syntax highlighting (mirrors SyntaxHighlighter) ----------
    const KW = new Set(['func', 'let', 'var', 'if', 'else', 'for', 'while', 'return', 'class', 'struct', 'enum', 'protocol', 'extension', 'import', 'guard', 'switch', 'case', 'default', 'break', 'continue', 'in', 'is', 'as', 'try', 'catch', 'throw', 'throws', 'async', 'await', 'static', 'private', 'public', 'internal', 'final', 'override', 'init', 'self', 'super', 'nil', 'true', 'false', 'null', 'undefined', 'new', 'this', 'const', 'function', 'export', 'from', 'interface', 'type', 'implements', 'extends', 'abstract', 'void', 'int', 'double', 'bool', 'String', 'late', 'required', 'factory', 'get', 'set', 'with', 'yield', 'def', 'elif', 'pass', 'lambda', 'None', 'True', 'False', 'and', 'or', 'not', 'package', 'fun', 'val', 'object', 'when', 'data', 'sealed', 'go', 'chan', 'defer', 'map', 'range', 'fn', 'mut', 'pub', 'impl', 'trait', 'use', 'mod', 'match', 'where', 'some', 'any', 'do', 'repeat', 'typealias', 'mixin', 'dynamic', 'of', 'delete', 'typeof', 'instanceof', 'unsafe', 'fileprivate', 'open', 'inout', 'echo', 'then', 'fi', 'esac', 'done', 'local']);
    const HASH = new Set(['py', 'sh', 'bash', 'zsh', 'rb', 'yaml', 'yml', 'toml', 'mk', 'makefile', 'dockerfile', 'r', 'pl', 'conf', 'cfg', 'ini', 'gitignore', 'env']);
    const SLASH = new Set(['swift', 'dart', 'js', 'jsx', 'ts', 'tsx', 'kt', 'kts', 'java', 'go', 'rs', 'c', 'h', 'cc', 'cpp', 'hpp', 'm', 'mm', 'cs', 'scala', 'groovy', 'gradle', 'php', 'css', 'scss', 'less', 'json5', 'proto']);
    const MARKUP = new Set(['html', 'xml', 'vue', 'svelte']);
    const OTHER = new Set(['lua', 'sql']);
    const ALIASES = { python: 'py', javascript: 'js', typescript: 'ts', kotlin: 'kt', shell: 'sh', console: 'sh', zsh: 'sh', yml: 'yaml', rust: 'rs', golang: 'go', 'objective-c': 'm', objc: 'm', 'c++': 'cpp', csharp: 'cs', jsonc: 'js', json: 'js' };
    const HL_CLASS = ['', 'hk', 'hn', 'hs', 'hc'];
    const hlCache = new Map();

    function highlight(code, lang) {
      const key = lang + '\0' + code;
      const hit = hlCache.get(key);
      if (hit !== undefined) return hit;
      const lower = lang.toLowerCase();
      const ext = ALIASES[lower] || (lang ? lower : 'txt');
      if (!(SLASH.has(ext) || HASH.has(ext) || MARKUP.has(ext) || OTHER.has(ext)) || !code || code.length >= 400000) return esc(code);
      const col = new Uint8Array(code.length);
      const paint = (re, v, test) => {
        let m;
        while ((m = re.exec(code))) {
          if (!m[0].length) { re.lastIndex++; continue; }
          if (!test || test(m[0])) col.fill(v, m.index, m.index + m[0].length);
        }
      };
      paint(/\b[A-Za-z_][A-Za-z0-9_]*\b/g, 1, w => KW.has(w));
      paint(/\b(?:0x[0-9a-fA-F]+|\d+(?:\.\d+)?)\b/g, 2);
      paint(/"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`/g, 3);
      const comment = SLASH.has(ext) ? /\/\/[^\n]*|\/\*[\s\S]*?\*\//g : HASH.has(ext) ? /(?:^|\s)#[^\n]*/gm : MARKUP.has(ext) ? /<!--[\s\S]*?-->/g : null;
      if (comment) paint(comment, 4);
      let out = '';
      for (let i = 0; i < code.length;) {
        const v = col[i];
        let j = i + 1;
        while (j < code.length && col[j] === v) j++;
        const t = esc(code.slice(i, j));
        out += v ? '<span class="' + HL_CLASS[v] + '">' + t + '</span>' : t;
        i = j;
      }
      remember(hlCache, key, out, 300);
      return out;
    }

    // ---------- Blocks → HTML ----------
    const isProse = b => b.k === 'h' || b.k === 'p' || b.k === 'ul' || b.k === 'q';
    const COPY_IDLE = () => py.sf('doc.on.doc', 11) + '<span>Copy</span>';
    const COPY_DONE = () => py.sf('checkmark', 11) + '<span>Copied</span>';

    // VStack(spacing: 10) between segments; inside a prose run, ProseRenderer paragraph spacing.
    function marginClass(prev, b) {
      if (!prev) return '';
      if (!isProse(prev) || !isProse(b)) return ' mt-10';
      if (prev.k === 'h') return b.k === 'h' ? ' mt-hh' : ' mt-gh';
      return b.k === 'h' ? ' mt-ggh' : ' mt-g';
    }

    function blockHTML(b, mt, streaming) {
      const key = mt + (streaming && b.k === 'code' ? '|s' : '');
      const memo = b._h || (b._h = {});
      if (memo[key] !== undefined) return memo[key];
      let h = '';
      switch (b.k) {
        case 'h':
          h = '<div class="md-h md-h' + Math.min(b.level, 3) + mt + '">' + inline(b.s) + '</div>';
          break;
        case 'p':
          h = '<div class="md-p' + mt + '">' + inline(b.s) + '</div>';
          break;
        case 'q':
          h = '<div class="md-q' + mt + '">' + inline(b.s) + '</div>';
          break;
        case 'ul':
          h = '<div class="md-ul' + mt + '">';
          for (const it of b.items) {
            h += '<div class="md-li"' + (it.indent ? ' style="padding-left:calc(' + it.indent + ' * var(--ind))"' : '') + '>' +
              '<span class="md-mk">' + esc(it.marker) + '</span><span class="md-lt">' + inline(it.text) + '</span></div>';
          }
          h += '</div>';
          break;
        case 'hr':
          h = '<div class="md-hr' + mt + '"></div>';
          break;
        case 'tbl': {
          const cols = Math.max(1, ...b.rows.map(r => r.length));
          h = '<div class="md-tbl' + mt + '"><div class="md-tg" style="grid-template-columns:repeat(' + cols + ',max-content)">';
          b.rows.forEach((row, i) => {
            for (let c = 0; c < cols; c++) {
              h += '<div' + (i === 0 ? ' class="md-th"' : '') + '>' + (c < row.length ? inline(row[c]) : '') + '</div>';
            }
            if (i === 0) h += '<div class="md-tl"></div>';
          });
          h += '</div></div>';
          break;
        }
        case 'code':
          h = '<div class="md-code' + mt + '"><div class="md-code-h"><span class="md-dot"></span>' +
            '<span class="md-lang">' + esc(b.lang || 'code') + '</span><span class="md-sp"></span>' +
            '<button class="md-copy" type="button">' + COPY_IDLE() + '</button></div>' +
            '<div class="md-code-s"><pre>' + (streaming ? esc(b.code) : highlight(b.code, b.lang)) + '</pre></div></div>';
          break;
      }
      memo[key] = h;
      return h;
    }

    function mdBlocks(text, streaming) {
      const blocks = parse(String(text ?? '').replace(/\r\n?/g, '\n'), streaming);
      const out = new Array(blocks.length);
      for (let i = 0; i < blocks.length; i++) out[i] = blockHTML(blocks[i], marginClass(blocks[i - 1], blocks[i]), streaming);
      return out;
    }

    // Replace only the blocks whose HTML changed: streaming touches just the tail, and a
    // selection in earlier blocks survives.
    const tpl = document.createElement('template');
    function patch(root, htmls) {
      let child = root.firstElementChild;
      for (const h of htmls) {
        if (child && child._h === h) { child = child.nextElementSibling; continue; }
        tpl.innerHTML = h;
        const node = tpl.content.firstElementChild;
        node._h = h;
        if (child) { const next = child.nextElementSibling; root.replaceChild(node, child); child = next; }
        else root.appendChild(node);
      }
      while (child) { const next = child.nextElementSibling; child.remove(); child = next; }
      for (let c = root.firstChild; c;) { const next = c.nextSibling; if (c.nodeType !== 1) c.remove(); c = next; }
    }

    py.md = (text, o) => {
      o = o || {};
      return '<div class="md' + (o.muted ? ' md-muted' : '') + '"' + (o.size ? ' style="--md-size:' + esc(o.size) + '"' : '') + '>' +
        mdBlocks(text, !!o.streaming).join('') + '</div>';
    };
    py.mdInto = (el, text, o) => {
      o = o || {};
      el.classList.add('md');
      el.classList.toggle('md-muted', !!o.muted);
      if (o.size) el.style.setProperty('--md-size', o.size); else el.style.removeProperty('--md-size');
      patch(el, mdBlocks(text, !!o.streaming));
    };
    py.mdInline = s => inline(String(s ?? ''));

    // ---------- Assistant text ----------
    py.renderers.text = (el, d, entry) => {
      const text = d.text || '';
      const w = el.parentElement;
      if (w) w.classList.toggle('py-empty', !text);
      if (!text) { el.textContent = ''; el._t = undefined; return; }
      let root = el.firstElementChild;
      if (!root || !root.classList.contains('py-txt') || root.nextSibling) {
        el.innerHTML = '<div class="py-txt"><div class="md"></div></div>';
        root = el.firstElementChild;
        el._t = undefined;
      }
      const streaming = !d.final;
      const key = (streaming ? 's' : 'f') + text;
      if (el._t !== key) {
        py.mdInto(root.firstElementChild, text, { streaming });
        el._t = key;
      }
      const acts = root.querySelector(':scope > .py-acts');
      if (d.final && !acts) {
        root.insertAdjacentHTML('beforeend', '<div class="py-acts"><button class="py-act" type="button" data-act="copy" title="Copy" aria-label="Copy">' +
          py.sf('doc.on.doc', 11) + '</button></div>');
      } else if (!d.final && acts) acts.remove();
    };

    // ---------- Thinking ----------
    py.renderers.thinking = (el, d, entry) => {
      const text = d.text || '';
      const w = el.parentElement;
      if (w) w.classList.toggle('py-empty', !text);
      if (!text) { el.textContent = ''; return; }
      const st = py.state(entry.id);
      let root = el.firstElementChild;
      if (!root || !root.classList.contains('py-think')) {
        el.innerHTML = '<div class="py-think"><button class="py-think-b" type="button">' +
          py.sf('chevron.right', 10).replace('class="sf"', 'class="sf py-chev"') +
          py.sf('brain', 11).replace('class="sf"', 'class="sf py-brain"') +
          '<span class="py-think-l"></span></button>' +
          '<div class="py-think-x"><div class="py-think-in"><div class="py-think-t"></div></div></div></div>';
        root = el.firstElementChild;
        root._label = null;
        root._text = '';
      }
      root.dataset.id = entry.id;
      root.classList.toggle('open', !!st.open);
      const btn = root.firstElementChild;
      btn.setAttribute('aria-expanded', st.open ? 'true' : 'false');
      const label = root.querySelector('.py-think-l');
      const want = d.final ? 'f' : 's';
      if (root._label !== want) {
        root._label = want;
        label.className = 'py-think-l' + (d.final ? '' : ' py-shimmer');
        label.textContent = d.final ? 'Thinking' : 'Thinking…';
      }
      const t = root.querySelector('.py-think-t');
      if (root._text !== text) {
        // Append the streamed delta to the existing text node so a selection survives.
        const node = t.firstChild;
        if (node && node.nodeType === 3 && root._text && text.startsWith(root._text)) node.appendData(text.slice(root._text.length));
        else t.textContent = text;
        root._text = text;
      }
    };

    // ---------- Clicks (capture: links here go through LinkBrowser, not core's handler) ----------
    document.addEventListener('click', e => {
      const target = e.target;
      if (!target || !target.closest) return;
      const a = target.closest('.md a');
      if (a) {
        e.preventDefault(); e.stopPropagation();
        const url = a.getAttribute('data-href');
        if (url) py.send('text.link', { url });
        return;
      }
      const cp = target.closest('.md-copy');
      if (cp) {
        e.preventDefault(); e.stopPropagation();
        const pre = cp.closest('.md-code') && cp.closest('.md-code').querySelector('pre');
        py.send('text.copy', { text: pre ? pre.textContent : '' });
        cp.innerHTML = COPY_DONE();
        clearTimeout(cp._timer);
        cp._timer = setTimeout(() => { cp.innerHTML = COPY_IDLE(); }, 1200);
        return;
      }
      const act = target.closest('.py-act[data-act="copy"]');
      if (act) {
        e.preventDefault(); e.stopPropagation();
        const w = act.closest('.e');
        const entry = w && py.entry(w.dataset.id);
        py.send('text.copy', { text: (entry && entry.data && entry.data.text) || '' });
        act.innerHTML = py.sf('checkmark', 11);
        clearTimeout(act._timer);
        act._timer = setTimeout(() => { act.innerHTML = py.sf('doc.on.doc', 11); }, 1200);
        return;
      }
      const tb = target.closest('.py-think-b');
      if (tb) {
        e.preventDefault(); e.stopPropagation();
        const root = tb.parentElement;
        const st = py.state(root.dataset.id);
        st.open = !st.open;
        root.classList.toggle('open', st.open);
        tb.setAttribute('aria-expanded', st.open ? 'true' : 'false');
      }
    }, true);
    """#
}
