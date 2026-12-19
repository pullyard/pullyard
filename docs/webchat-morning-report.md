# Web chat: overnight report

## Status

The chat transcript is now an HTML page in a `WKWebView`. It is **the default**.

- Back to the old table chat: `PULLYARD_EXPERIMENT=tablechat`.
- The very old SwiftUI chat: `PULLYARD_EXPERIMENT=swiftuichat`.
- Switch: `Sources/PullYard/Features/Claude/Chat/ChatViews.swift`, top of `body`.

Nothing is committed.

## Verified automatically

These were checked with fixture data plus JS clicks in the page, by reading what the app actually
sends to the CLI.

| Check | Result |
|---|---|
| AskUserQuestion: options selectable (multi-select and single-select), Submit | OK. Sends `answers: {"Which platforms…": "macOS, Linux", "Which channel?": "Beta"}` |
| AskUserQuestion: Skip | OK. `deny`, "The user skipped the question" |
| Bash permission: Allow (and ⌘↩) | OK. `allow` with `updatedInput` |
| Bash permission: Deny | OK. `deny`, "The user declined this action" |
| "Always allow Bash(git push…)" button | Present |
| Images: user bubble, tool image strip, base64 screenshot | 7 of 7 load, none broken |
| File chips in the user message (png, mp4, swift) | 4 of 4 render; a click opens Quick Look (same as native) |
| SF Symbols icons (`pyres://sf`) | Load (HTTP 200). Fixed the CORS issue that left icons blank |
| Empty chat welcome | Renders |
| Markdown, thinking, tools, diff, todos, Task children, notices, working indicator | Render with no JS errors |
| 120 Hz | WebKit's 60 fps cap is disabled (measured 120 fps earlier) |

Video: the native chat has no video player either. A video shows as a file chip that opens in
Quick Look, and the web chat does the same.

## Not verified: visual 1:1 vs native

Around 23:50 the screen locked, and a locked Mac doesn't draw WebKit, so screenshots came out
blank. Before the lock, the side-by-side comparison showed these differences:

- **Fixed but not re-checked by eye:**
  - icons (CORS);
  - Allow/Deny button and field sizes were too big and pill-shaped. They are now native size.
- **Possibly still different:**
  - an empty box above the AskUserQuestion card;
  - the card's "✋ AskUserQuestion" header;
  - small spacing differences.

Please look at these first.

## Dev harness, to repeat the tests

- Fixture: `PULLYARD_CHAT_FIXTURE=full|p1|p2|p3|empty` opens a demo tab with fake CLI events. It
  logs what is sent to `~/Library/Logs/PullYard/chat-fixture.log`.
- JS in the page: `PULLYARD_WEBCHAT_EVAL=/path/script.js`, with `PULLYARD_WEBCHAT_EVAL_DELAY=7`.
  Use `py.send('core.log', {text})` to write into the same log.

Example:

```
open --env PULLYARD_CHAT_FIXTURE=p3 build/PullYard.app
```
