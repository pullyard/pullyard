# Handoff: scroll lag on 120 Hz (ProMotion) — macOS app

Status as of 2026-11-30. Branch `dev`, nothing committed.

## Problem
Scrolling lags everywhere in the main window (chat, Jira board horizontal scroll,
sessions list) on a 120 Hz ProMotion Mac. Same app is smooth on a 60 Hz MacBook Air.
Telegram / Claude Desktop are smooth on the same Mac.

## What traces showed (Time Profiler, ~/Desktop/chat.trace, ~/Desktop/board.trace)
- Main thread ~85–90% busy during scroll, no hangs. Per-frame cost ~7–8 ms → fits
  16.6 ms (60 Hz), misses 8.3 ms (120 Hz).
- App's own code ~1% of samples; everything is SwiftUI/AppKit framework work.
- Chat trace breakdown: SwiftUI layout/render each frame ~31%, MenuBarExtra ↔
  NSStatusItem KVO loop ~13% (FIXED), `-[NSWindow _resetDragMarginsIfNeeded]`
  (walks whole SwiftUI responder tree incl. every NSTextView) ~12%, tracking areas ~6%,
  hover hit-test ~4%.
- Board trace (after menu bar fix): loop gone. Layout/render ~42%, CA commit ~20%,
  CPU redraw of text/gradients ~16% (even sidebar `SessionIndicatorDot` gradient is
  redrawn while scrolling the board → whole window redisplays), drag margins ~11%,
  hover ~6.5%.

## Done (uncommitted)
1. `Sources/PullYard/Features/MenuBar/MenuBarStatusItem.swift` — AppKit NSStatusItem +
   NSPanel replacing SwiftUI `MenuBarExtra` (removed from `PullYardApp.swift`,
   `MenuBarLabel` deleted). `WindowOpener` captures `openWindow` in `RootView`.
   Confirmed in board.trace: replicant/MenuBarExtra samples = 0.
2. `Sources/PullYard/Shared/ScrollIsland.swift` — hosts a view in its own NSHostingView
   with selected env forwarded. NOT wired anywhere. Benchmarks show NO gain
   (an earlier "5–10x" result was noise). Forwarding the whole `EnvironmentValues`
   made it slow. Candidate for deletion.
3. `Tests/PullYardTests/ChatScrollPerfTests.swift` — added `testShell*` and
   `testChrome*` (run with `PULLYARD_PERF=1 swift test --filter ChatScrollPerfTests/...`).

## Benchmark findings
- The chat list itself is fast: p50 ~1.5–1.9 ms per scroll step, even next to a heavy
  sidebar.
- On-screen windows WITHOUT a toolbar: p50 19–28 ms; WITH unified toolbar: 1.7 ms.
  Reproducible, unexplained. Main window has a toolbar, so this doesn't explain the app.
- Conclusion: the benchmark does not reproduce the real lag. Something specific to the
  real window (real data, inspector, edge-reveal panels, SwiftUI toolbar items +
  `ToolbarBridge` preference updates, hover with cursor over content, size) costs it.

## Next step (agreed plan)
1. Add an in-app scroll probe: launch flag/env (e.g. `PULLYARD_AUTOSCROLL=1`) →
   after a delay, find the NSScrollView under the mouse (or largest in key window),
   scroll it at display rate for ~5 s via CADisplayLink, log p50/p90/>8.3 ms frame times
   to a file (e.g. ~/Library/Logs/PullYard/scroll-perf.log).
2. Add env toggles to switch suspects off one at a time (hover/help on rows, edge
   panels, toolbar items, inspector, window drag region), run the real app, compare.
3. Fix whatever moves the number; verify on the 120 Hz display.

Running the dev build requires quitting the user's PullYard first (same bundle id/data;
running agents stop). Build: `./scripts/build.sh` → `build/PullYard.app`.

Other notes: Darwin 27 / macOS 27. No global FPS cap exists in the project.

## Update 2026-11-30 (session 2): in-app scroll probe added
`Sources/PullYard/Shared/ScrollProbe.swift`, started from `PullYardApp.init` only when
`PULLYARD_AUTOSCROLL=1`. Log: `~/Library/Logs/PullYard/scroll-perf.log`. Env vars documented
at the top of the file. Example:

    PULLYARD_AUTOSCROLL=1 PULLYARD_AUTOSCROLL_SECTION=claude PULLYARD_AUTOSCROLL_SECONDS=4 \
    PULLYARD_AUTOSCROLL_PASSES=base,cursor,base,cursor PULLYARD_AUTOSCROLL_QUIT=1 \
    build/PullYard.app/Contents/MacOS/PullYard

Gotchas found while building it:
- `NSEvent(cgEvent:)` has no window; `postToPid` events never arrive. Working route: place the
  CGEvent so `locationInWindow` = target point, then `window.sendEvent`.
- Responsive scrolling applies events async → measure movement between frames, not across send.
- Must start scrolling toward the side with room, flip without ending the gesture.

Findings (120 Hz built-in display, window 1725x991):
- Synthetic scroll with cursor OUTSIDE content: chat main thread busy p50 ~4.5 ms, 0–13% drops
  (noisy run to run); Jira board busy p50 ~5 ms, 0% drops. Main thread fits 8.3 ms.
- `cursor` pass (real pointer parked over the scrolled content): chat 23–24% drops, busy p90
  15–18 ms, in two runs — even with `cursor-direct` (no events, clip view moved directly), so the
  cost is hover/tracking-area work as rows move under a stationary cursor. One later run showed
  only 4% → noisy; an interleaved base/cursor ×4 run was in flight at session end (check log).
- Board: cursor makes no difference.
- `unmovable`, `notoolbar`, `notracking` passes all looked better than base in single runs but
  base itself was noisy; not conclusive yet.

Next:
1. Read the interleaved run in the log; repeat it 2–3 times to confirm cursor-over-chat effect.
2. If confirmed: run `cursor+notracking` and sample (`sample PullYard 6`) during a cursor pass;
   suspects in chat rows: `.onHover`, `.help`, `onContinuousHover`, `HoverTip`.
3. Wire app-level toggles via `ScrollProbe.off("nohover")` etc. (hook exists, not used yet).

Interleaved run result (chat, 4 s each): base 3% drops ×4 (busy p90 ~4.7 ms). Cursor passes
are bimodal: 20% / 3% / 4% / 21%. The two bad passes also scrolled faster (25–27 pt/frame vs
~19), so the cost may come from a specific part of the chat (which rows are under the cursor or
passing by), not from the cursor alone. Board: 0–1% in every pass. Next: log the scroll
position per pass and sample only during a bad cursor pass.

## Update 2026-11-30 (session 2, end): Jira board root cause found
Board now has ~1055 views. Probe `direct` passes on board: 53–65% dropped frames at 120 Hz,
main thread 18–22 ms/frame. Cursor irrelevant. `sample` during scroll: ~50% of main thread in
CPU layer redraw (`CALayer _display` → `PaintShapeLayer.draw` → `CGContextDrawLinearGradient`,
`rgba64_shade`, `rgba64_image_mark`). Source: gradient `strokeBorder(LinearGradient…)` in
`PYCardSurface` (Shared/PYDesign.swift) on every card — SwiftUI rasterises it on CPU and
redraws it every scroll frame.

A/B (launch flag `PULLYARD_EXPERIMENT=…`, read via `ScrollProbe.experiment(_:)`):
- none:      65% / 53% drops, busy p50 22 / 18 ms
- flatcard:  11% / 35% drops, busy p50 9 / 7.6 ms   ← solid `Color.syLine` stroke
- nocolgrad: 59% drops (column header gradient is NOT the problem)
Run was stopped there by the user.

Experiment hooks currently in code (remove when fixing): `PYDesign.swift` flatcard branch,
`JiraBoardView.swift` nocolgrad opacity.

Next:
1. Fix PYCardSurface: solid stroke, or keep the highlight but render it cheaply
   (e.g. top highlight as a separate non-gradient inner stroke / cached layer). Re-measure.
2. Remaining ~8–9 ms/frame after flatcard: re-sample; `rgba64_image_mark` (images/avatars?)
   is the next suspect. Target < 8.3 ms p90.
3. Speed: user wants faster back-and-forth scroll in probe — use PULLYARD_AUTOSCROLL_SPEED=3000+.
4. Apply same check to other screens using pyCardSurface (chat, lists).

## Update 2026-11-30 (session 2, late): fixes landed (uncommitted)
1. Jira board: per-card `dropDestination` (one AppKit view per card; AppKit walks every view on
   each scroll frame and it also forced CPU redraw of card gradients) replaced by one
   `CardListDropDelegate` per column that maps the pointer to a card via measured frames.
   Board main thread 18–22 ms → ~2.5 ms per frame; user's live trace ~110 FPS.
   Drag-reorder + insertion mark need a manual check.
2. `Shared/ScrollActivity.swift`: one local scroll-event monitor (trackpad phases, momentum,
   wheel) sets `ScrollActivity.active`; `onScrollSafeHover` skips hover-in while set. All 57
   `.onHover` call sites switched (two NSCursor push/pop handlers left as `.onHover`).
3. Card border gradient kept (cost disappeared with fix 1).

Latest live trace during the user's fast scroll: main thread idle 99.8%, ~30 hitches in 16 s,
mostly single-frame. Remaining perceived jank not yet located — ask which screen.
Remaining per-row drop targets: agent session rows (ClaudeViews.swift ~2932).
Instruments leaves huge `instruments*.ktrace` files in $TMPDIR (8–13 GB each) — delete after.

## Update 2026-11-30 (session 2, part 2): concurrent scrolling app-wide

Root cause of the remaining micro-lag: SwiftUI `ScrollView` on macOS (`HostingScrollView`) always
scrolls on the main thread (`NSScrollingBehaviorSingleThreadedVBL`). Any main-thread frame over
8.3 ms drops a frame at 120 Hz. AppKit's concurrent ("responsive") scrolling moves already-drawn
content on a separate thread, like Chromium's compositor (which is why Claude Code Desktop, an
Electron app, feels smooth). AppKit opts a scroll view in via private
`-[NSScrollView _canOptInToConcurrentScrolling]`:

| document view | concurrent |
|---|---|
| `NSTableView` | yes |
| flipped plain `NSView` containing an `NSHostingView` | yes |
| `NSHostingView` directly | no |
| SwiftUI `ScrollView` | no |

What was built:
- `Shared/PYScrollView.swift`: drop-in `ScrollView` replacement. It uses an `NSScrollView` whose
  flipped document holds one `NSHostingView`, and expands `prepareContent` by 2× the viewport.
  - Environment values are forwarded into the separate graph through `PYScrollEnvironment`.
  - `PYScrollProxy` and `.pyScrollID` replace `ScrollViewReader`.
  - With a nil proposal it hugs the measured content size.
- `Features/Claude/Chat/ChatTableList.swift`: the chat is an `NSTableView` with per-row
  `NSHostingView` cells, a height cache and per-kind reuse. The old SwiftUI path stays behind
  `PULLYARD_EXPERIMENT=swiftuichat`.
- Migrated: Jira board (outer + columns), session list, Overview, Jira tab, Implement form
  questions, Review panel, image viewer, inspector PR summary, command palette, Quick Open,
  project picker, Claude auth, Fix/Resolve sheets, Login, Update, Shortcuts, Licenses.
- Probe: `concurrentScrolling=true` on board vertical and horizontal. Board columns: 0% drops
  at 120 Hz.

Limits and rules:
- Content is laid out in full (not lazy). Keep `ScrollView`, or use an `NSTableView` like
  `ChatTableList`, for lists that can pass about 500 rows (backlog, repo picker, chat tasks panel).
- `dismiss`, `openWindow`, `openSettings`, `focusedSceneValue` and an outer `@FocusState` don't
  cross into the hosted graph. Neither does `.tint`.
- `.scrollPosition`, `.scrollTargetLayout`, `.contentMargins` and `.liveRefresh` (Projects) are
  not supported.
- Moving the outer horizontal board scroll costs about 15 ms per frame in a synthetic clip move:
  the nested column hosting views re-layout because their in-window geometry changes. The user
  reports real trackpad scrolling as smoother, so this wasn't pursued. If it shows up, flatten
  the columns into one table or one hosting view.
- Not yet migrated: popovers and sheets skipped for the earlier sizing gap, which is now fixed in
  `PYScrollView` but untested there.

## Update 2026-12-01: WKWebView chat reaches Claude Code Desktop smoothness (user: 100/100)

The native `ChatTableList` (concurrent `NSTableView`) got the chat to "good, not Claude-level".
Rows are still created and measured on the main thread, and height corrections fight the
scrolling thread. That table change, which defers height flushes during live scroll, helped but
wasn't enough.

Prototype `Features/Claude/Chat/ChatWebList.swift`, enabled with `PULLYARD_EXPERIMENT=webchat`:
- The transcript is an HTML page in `WKWebView`, which scrolls on WebKit's threaded scrolling
  tree with GPU tiles, like Chromium in Electron.
- Swift serialises `ChatDisplayItem`s in `body` (so observation tracks streaming) and diffs them
  in the coordinator. It sends only changed items plus the order via `py.apply(json)`, coalesced
  to one bridge call per runloop turn.
- The key finding: WebKit's `PreferPageRenderingUpdatesNear60FPSEnabled` defaults to on. It caps
  rendering near 60 FPS even on ProMotion (measured rAF: 60.5 on, 120 off). `WebKitFeatures.set`
  turns it off through the `WKPreferences` `_features` / `_setEnabled:forFeature:` SPI. Without
  this the web chat felt about 80%.
- No `content-visibility: auto`: all entries are rendered up front so nothing paints mid-scroll.

Status: display-only prototype. Missing: in-message buttons and actions, search, jump-to-latest,
the working indicator and footer, images, diffs, agent questions and permissions, and full
visual parity. Next step: port these, keeping interactive pieces (composer, permissions,
questions) native where possible.

## Web chat is now the default (2026-12-01)

`ChatViews.swift` now renders `WebChatView` unless you set `PULLYARD_EXPERIMENT=tablechat` (or
`swiftuichat`). See `notes/webchat-morning-report.md` for:

- what was verified, which covers questions, permissions, images, file chips and the welcome
  screen;
- the visual-parity items still open.
