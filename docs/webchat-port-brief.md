# Web chat port: shared brief

This brief covers porting the PullYard chat transcript from SwiftUI to HTML/CSS/JS rendered in
a `WKWebView`. The goal is 1:1 parity with the current native chat: the same layout, spacing,
colours, fonts (in the chat, everything is about 8% larger, which the CSS variables already
apply), icons, hover states, animations, interactions and behaviour. The user wants "no
difference at all", except that the web version scrolls like Claude Code Desktop.

Read first: `Sources/PullYard/Features/Claude/Chat/Web/WebChatCore.swift`. Its header comment
is the contract. Summary:

**Swift side (your module enum):**
- **Serializers.** They are `@MainActor static func … -> [String: Any]`, and they run inside
  SwiftUI `body`. Every observable property they read is tracked, so streaming changes re-run
  them.
  - Return only JSON-safe values: String, Bool, Int, Double, arrays, dicts.
  - Keep them cheap, because they run on every token. Truncate huge outputs the same way the
    native view does.
  - Precompute in Swift whatever needs app logic (relative paths, tool summaries, diff lines,
    icons, colours by state). The JS should just render.
- **`handle(action, payload, ctx)`.** It receives `py.send("<module>.<action>", payload)` from
  the page. Call the same Swift functions the native view calls: `chat.…`, `ctx.app.…`,
  `ChatQuickLook.shared…`, `NSPasteboard`, etc.
- **`WebChatContext`.** Gives you `tab`, `chat`, `app`, `folder`, and three ways to load media:
  - `dataURL(data, mime:, key:)` for in-memory bytes;
  - `fileURL(path)` for files on disk (img, video and pdf all load, since the page has file
    read access);
  - `imageURL(nsImage, key:)` for an `NSImage`.

**JS side (your module's `static let js`, wrapped in its own IIFE):**
- `py.renderers[kind] = (el, data, entry) => {}` renders into the entry's content element.
  - It is called again whenever that entry's JSON changes, for example on each streaming token.
  - Patch the DOM where reasonable, and keep UI state such as "expanded" in `py.state(entry.id)`
    so it survives re-renders.
  - `entry.start` is true for the first entry of an agent turn (its wrapper gets class `start`).
- Helpers:
  - `py.esc(s)`;
  - `py.sf(name, sizePx, weight)` returns the SF Symbol as a `currentColor` mask span. Use the
    exact same symbol names as the SwiftUI code;
  - `py.md(text)` is markdown, provided by WebChatText;
  - `py.send(action, payload)`;
  - `py.follow()` re-pins to the bottom after you change the size of something while pinned
    (a ResizeObserver already handles most cases);
  - `py.reduced` is the reduce-motion flag;
  - `py.hooks.afterRender.push((wrapper, entry) => {})`.
- CSS variables:
  - `--sy-<token>` holds every Theme colour, in kebab-case. `Color.syMuted` → `var(--sy-muted)`,
    `Color.syLineStrong` → `var(--sy-line-strong)`, `syAgentAccent` → `var(--sy-agent-accent)`.
    The value is resolved for the current light/dark appearance.
  - `--fs-<style>` holds font sizes:
    - `.syBody` → `var(--fs-body)`;
    - `.syCallout` → `--fs-callout`;
    - `.sySubheadline` → `--fs-subheadline`;
    - `.syFootnote` → `--fs-footnote`;
    - `.syCaption` → `--fs-caption`;
    - `.syCaption2` → `--fs-caption2`;
    - `.syHeadline` → `--fs-headline` (semibold);
    - `.syTitle3` → `--fs-title3`.
  - `.sy(size: N)` → `calc(Npx * var(--zoom))`.
  - Monospaced text uses `font-family: var(--mono)`.
- Opacity modifiers like `Color.syText.opacity(0.06)` →
  `color-mix(in srgb, var(--sy-text) 6%, transparent)`.
- Animations:
  - `Motion.spring` (response 0.32, damping 0.82) → about `.32s cubic-bezier(.2,.9,.3,1)`.
  - `Motion.fade` → `.2s ease-out`.
  - `Motion.quick` → `.22s` snappy.
  - `Motion.insert` / `rowIn` → `.45s cubic-bezier(.22,1,.36,1)`.
  - Transitions:
    - `.rise`: opacity plus 8px of y offset;
    - `.pop`: opacity plus 4px;
    - `.reveal`: opacity plus -6px on insert.
  - Expand/collapse that animates height: use a grid-template-rows 0fr→1fr transition, or
    measured max-height.
  - Respect `py.reduced`.
- Hover effects (`onScrollSafeHover`, `HoverHighlight`): use CSS `:hover`. They're cheap in
  WebKit, so no scroll gating is needed.

**Rules:**
- Only edit your own module file(s) listed in your task. The one exception: you may make
  visibility-only edits in other files, removing `private`/`fileprivate` from a type or func
  you need to call. Keep those to single-line edits.
- Do not edit `WebChatCore.swift`. If you need a core change, describe it in your report.
- Compile-check only your files, with
  `swift build --product PullYard 2>&1 | grep -A4 "<YourFile>.swift"`. Other agents edit
  other files at the same time, so ignore errors elsewhere. SwiftPM serialises concurrent
  builds, so expect waits. Don't run `./scripts/build.sh`, don't launch the app, and don't
  commit.
- The native SwiftUI code stays in place, because the table chat still uses it. Port it; don't
  delete it.
- Report back:
  - what you ported;
  - anything not ported 1:1, and why;
  - the actions you wired up;
  - any core changes you need.
