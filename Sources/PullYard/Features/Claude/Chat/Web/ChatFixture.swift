import AppKit
import Foundation

/// Dev-only chat fixture for checking the chat UI without a live agent.
///
/// `PULLYARD_CHAT_FIXTURE=full` opens a demo tab and feeds it the same stream-json events the
/// Claude CLI sends: rich markdown, thinking, grouped tools, an Edit diff, Bash output and an
/// error, todos, a sub-agent with child tools, image results, file and video attachments, notices,
/// a Bash permission request and an AskUserQuestion with two questions. `=empty` opens an empty
/// chat (welcome screen). Everything the chat sends back to the "CLI" (permission answers,
/// question answers, messages) is appended to `~/Library/Logs/PullYard/chat-fixture.log`.
///
/// `PULLYARD_WEBCHAT_EVAL=/path/script.js` runs that script in the web chat page a few seconds
/// after load (for scripted clicks); `py.send('core.log', {text})` from it lands in the same log.
@MainActor
enum ChatFixture {
    static let env = ProcessInfo.processInfo.environment
    static var mode: String? { env["PULLYARD_CHAT_FIXTURE"] }

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/PullYard/chat-fixture.log")

    static func log(_ text: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(text)\n"
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    static func start(app: AppModel) {
        guard let mode else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { open(mode: mode, app: app) }
    }

    private static func open(mode: String, app: AppModel) {
        let folder = makeFolder()
        let tab = app.claude.openDemoTab(folder: folder, title: "Chat fixture")
        app.section = .claude
        guard let chat = tab.chat else { return log("no chat on demo tab") }
        chat.running = true
        chat.transport = { object in
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            log("SENT " + (String(data: data, encoding: .utf8) ?? "?"))
            return true
        }
        chat.model = "claude-sonnet-5-5"
        log("fixture opened mode=\(mode) folder=\(folder)")
        guard mode != "empty" else { return }
        feed(chat, folder: folder)
    }

    private static func makeFolder() -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PullYardChatFixture", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir.appendingPathComponent("Sources", isDirectory: true), withIntermediateDirectories: true)
        try? "import Foundation\n\nstruct Order { let id: String }\n".write(to: dir.appendingPathComponent("Sources/Order.swift"), atomically: true, encoding: .utf8)
        if let png = picture(title: "Screenshot", hue: 0.6) { try? png.write(to: dir.appendingPathComponent("screenshot.png")) }
        if let png = picture(title: "Mockup", hue: 0.05) { try? png.write(to: dir.appendingPathComponent("mockup.png")) }
        let video = URL(fileURLWithPath: "/tmp/pyfx/demo.mp4")
        if fm.fileExists(atPath: video.path) { try? fm.removeItem(at: dir.appendingPathComponent("demo.mp4")); try? fm.copyItem(at: video, to: dir.appendingPathComponent("demo.mp4")) }
        return dir.path
    }

    static func picture(title: String, hue: CGFloat) -> Data? {
        let size = NSSize(width: 480, height: 300)
        let image = NSImage(size: size, flipped: false) { rect in
            NSGradient(starting: NSColor(hue: hue, saturation: 0.6, brightness: 0.8, alpha: 1),
                       ending: NSColor(hue: hue + 0.15, saturation: 0.7, brightness: 0.6, alpha: 1))?.draw(in: rect, angle: 35)
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            (title as NSString).draw(in: rect.insetBy(dx: 16, dy: 120),
                                     withAttributes: [.font: NSFont.systemFont(ofSize: 28, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: style])
            return true
        }
        return image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
    }

    private static func text(_ id: String, _ body: String) -> ChatText {
        let t = ChatText(id: id, text: body)
        t.finalized = true
        return t
    }

    private static func assistant(_ chat: ChatSession, id: String, parent: String? = nil, _ blocks: [[String: Any]]) {
        var o: [String: Any] = ["type": "assistant", "message": ["id": id, "model": "claude-sonnet-5-5", "content": blocks]]
        if let parent { o["parent_tool_use_id"] = parent }
        chat.handle(o)
    }

    private static func result(_ chat: ChatSession, _ toolID: String, _ content: Any, error: Bool = false, structured: [String: Any]? = nil) {
        var o: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": toolID, "content": content, "is_error": error]]]]
        if let structured { o["tool_use_result"] = structured }
        chat.handle(o)
    }

    private static func tool(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": input]
    }

    /// `full` feeds everything; `p1` user + thinking + markdown, `p2` tools, `p3` notices +
    /// permission + question + working (each fits about one screen, for side-by-side checks).
    private static func part(_ name: String) -> Bool {
        let m = mode ?? "full"
        return m == "full" || m == name
    }

    private static func feed(_ chat: ChatSession, folder: String) {
        if part("p1") {
        let attach = picture(title: "Checkout failed", hue: 0.7).map { ChatImage(data: $0, mediaType: "image/png") }
        chat.items.append(.user(id: "fx-u1", text: """
        Проверь чекаут: на плохой сети падает. Скриншот приложил, плюс видео и макет.

        @screenshot.png @demo.mp4 @mockup.png @Sources/Order.swift
        """, images: attach.map { [$0] } ?? []))
        chat.items.append(.thinking(text("fx-k1", "The failure is a dropped request on submit. A bounded retry with backoff around the network call fixes it; the retry must reuse the idempotency key so a retried payment can't charge twice.")))

        assistant(chat, id: "fx-m1", [["type": "text", "text": """
        ## Plan

        I'll wrap the submit call in a **retry with backoff** and keep the *idempotency key* stable. Steps:

        1. Read `CheckoutClient.swift` and the tests
        2. Add `retry(times:)` with exponential backoff
        3. Run the test suite

        > Payments must stay idempotent — a retried request reuses the same key.

        | Attempt | Delay |
        |---|---|
        | 1 | 200 ms |
        | 2 | 400 ms |
        | 3 | 800 ms |

        ```swift
        func retry<T>(times: Int, _ body: () async throws -> T) async throws -> T {
            for attempt in 0..<times {
                do { return try await body() } catch { try await Task.sleep(for: .milliseconds(200 << attempt)) }
            }
            return try await body()
        }
        ```

        See [the URLSession docs](https://developer.apple.com/documentation/foundation/urlsession) for timeouts.

        ---
        """]])

        }
        if part("p2") {
        assistant(chat, id: "fx-m2", [
            tool("fx-read1", "Read", ["file_path": folder + "/Sources/Order.swift"]),
            tool("fx-grep1", "Grep", ["pattern": "submit\\(", "path": folder + "/Sources"]),
            tool("fx-glob1", "Glob", ["pattern": "**/*.swift"]),
            tool("fx-read2", "Read", ["file_path": folder + "/screenshot.png"]),
        ])
        result(chat, "fx-read1", "     1\timport Foundation\n     2\t\n     3\tstruct Order { let id: String }\n")
        result(chat, "fx-grep1", "Sources/CheckoutClient.swift:12:    func submit(_ order: Order) async throws -> Receipt")
        result(chat, "fx-glob1", folder + "/Sources/Order.swift\n" + folder + "/Sources/CheckoutClient.swift")
        result(chat, "fx-read2", [["type": "text", "text": "Image file"]])

        assistant(chat, id: "fx-m3", [tool("fx-edit1", "Edit", [
            "file_path": folder + "/Sources/Order.swift",
            "old_string": "struct Order { let id: String }",
            "new_string": "struct Order {\n    let id: String\n    let idempotencyKey: UUID\n}",
        ])])
        result(chat, "fx-edit1", "The file has been updated.", structured: ["filePath": folder + "/Sources/Order.swift", "structuredPatch": [[
            "oldStart": 1, "oldLines": 3, "newStart": 1, "newLines": 6,
            "lines": [" import Foundation", " ", "-struct Order { let id: String }", "+struct Order {", "+    let id: String", "+    let idempotencyKey: UUID", "+}"],
        ]]])

        assistant(chat, id: "fx-m4", [tool("fx-bash1", "Bash", ["command": "swift test --filter CheckoutTests", "description": "Run checkout tests"])])
        result(chat, "fx-bash1", (1...40).map { "Test Case 'CheckoutTests.test\($0)' passed (0.0\($0 % 9) seconds)." }.joined(separator: "\n") + "\nExecuted 40 tests, with 0 failures in 1.23 seconds")

        assistant(chat, id: "fx-m5", [tool("fx-bash2", "Bash", ["command": "swift build -c release", "description": "Release build"])])
        result(chat, "fx-bash2", "error: no such module 'PaymentsKit'\nerror: fatalError", error: true)

        assistant(chat, id: "fx-m6", [tool("fx-todo", "TodoWrite", ["todos": [
            ["content": "Read the checkout client", "status": "completed", "activeForm": "Reading the checkout client"],
            ["content": "Add retry with backoff", "status": "in_progress", "activeForm": "Adding retry with backoff"],
            ["content": "Run the test suite", "status": "pending", "activeForm": "Running the test suite"],
        ]])])
        result(chat, "fx-todo", "Todos have been modified successfully.")

        assistant(chat, id: "fx-m7", [tool("fx-task", "Task", ["description": "Audit payment retries", "prompt": "Find every payment call and check idempotency", "subagent_type": "general-purpose"])])
        assistant(chat, id: "fx-m7a", parent: "fx-task", [tool("fx-task-grep", "Grep", ["pattern": "charge\\(", "path": folder])])
        result(chat, "fx-task-grep", "Sources/Payments.swift:40: charge(order)")
        assistant(chat, id: "fx-m7b", parent: "fx-task", [tool("fx-task-read", "Read", ["file_path": folder + "/Sources/Order.swift"])])
        result(chat, "fx-task-read", "struct Order { let id: String }")
        assistant(chat, id: "fx-m7c", parent: "fx-task", [["type": "text", "text": "All payment calls go through `charge(order)`; it passes the idempotency key."]])
        result(chat, "fx-task", "All payment calls reuse the idempotency key. No changes needed.")

        assistant(chat, id: "fx-m8", [tool("fx-fetch", "WebFetch", ["url": "https://developer.apple.com/documentation/foundation/urlsession", "prompt": "Timeout defaults"])])
        result(chat, "fx-fetch", "URLSession's default request timeout is 60 seconds.")

        if let shot = picture(title: "Simulator", hue: 0.35) {
            assistant(chat, id: "fx-m9", [tool("fx-shot", "mcp__simulator__screenshot", ["device": "iPhone 17 Pro"])])
            result(chat, "fx-shot", [["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": shot.base64EncodedString()]]])
        }

        }
        if part("p3") {
        assistant(chat, id: "fx-m10", [["type": "text", "text": "Done. `CheckoutClient.submit` now retries up to three times. Tests pass; the release build needs `PaymentsKit` linked."]])
        chat.items.append(.notice(id: "fx-n1", text: "Model changed to Sonnet", isError: false))
        chat.items.append(.notice(id: "fx-n2", text: "Message was not delivered: the agent process is gone", isError: true))

        chat.items.append(.user(id: "fx-u2", text: "Ок, залей фикс и спроси меня про платформы релиза", images: []))
        assistant(chat, id: "fx-m11", [tool("fx-perm-bash", "Bash", ["command": "git push origin feat/checkout-retry", "description": "Push the branch"])])
        chat.handle(["type": "control_request", "request_id": "fx-perm-1", "request": [
            "subtype": "can_use_tool", "tool_name": "Bash", "tool_use_id": "fx-perm-bash",
            "input": ["command": "git push origin feat/checkout-retry", "description": "Push the branch"],
            "permission_suggestions": [["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "git push:*"]], "behavior": "allow", "destination": "localSettings"]],
        ]])
        chat.handle(["type": "control_request", "request_id": "fx-question", "request": [
            "subtype": "can_use_tool", "tool_name": "AskUserQuestion",
            "input": ["questions": [
                ["question": "Which platforms should this release cover?", "header": "Platforms", "multiSelect": true, "options": [
                    ["label": "macOS", "description": "Universal build, notarized"],
                    ["label": "Windows", "description": "MSIX package"],
                    ["label": "Linux", "description": "Flatpak and AppImage"],
                ]],
                ["question": "Which channel?", "header": "Channel", "multiSelect": false, "options": [
                    ["label": "Stable", "description": "Everyone gets it"],
                    ["label": "Beta", "description": "Opt-in testers only"],
                ]],
            ]],
        ]])
        chat.busy = true
        }
        log("fixture fed: \(chat.items.count) items, pending=\(chat.pendingCount)")
    }
}
