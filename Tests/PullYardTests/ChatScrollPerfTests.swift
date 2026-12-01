import AppKit
import SwiftUI
import XCTest
@testable import PullYard

@MainActor
final class ChatScrollPerfTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PULLYARD_PERF"] == "1")
        _ = NSApplication.shared
    }

    private func makeChat(turns: Int = 40) -> ChatSession {
        let chat = ChatSession(folder: NSTemporaryDirectory(), configDir: nil)
        var items: [ChatItem] = []
        for turn in 0..<turns {
            items.append(.user(id: "q\(turn)", text: "Question \(turn): can you check why the build fails and fix the failing tests in the chat module?", images: []))
            for k in 0..<4 {
                let call = ChatToolCall(id: "t\(turn)-\(k)", name: k % 2 == 0 ? "Bash" : "Read")
                call.input = k % 2 == 0 ? ["command": "swift build 2>&1 | tail -\(k + 5)"] : ["file_path": "/tmp/project/Sources/File\(k).swift"]
                call.status = .done
                call.resultText = (0..<30).map { "output line \($0) for step \(k)" }.joined(separator: "\n")
                items.append(.tool(call))
            }
            let text = ChatText(id: "a\(turn)", text: Self.answer(turn))
            text.finalized = true
            items.append(.text(text))
        }
        chat.items = items
        return chat
    }

    private static func answer(_ turn: Int) -> String {
        var parts = ["## Result \(turn)", "The build failed because **`ChatTimeline`** measured rows before the window had a width. Here is what changed:"]
        for i in 0..<6 {
            parts.append("- Step \(i): updated `File\(i).swift` so the layout pass reads the cached height and skips the *second* measurement.")
        }
        parts.append("```swift\nfunc measure(_ row: Int) -> CGFloat {\n    let width = table.bounds.width\n    return heights[row] ?? estimate(width)\n}\n```")
        for i in 0..<4 {
            parts.append("Paragraph \(i). The scroll view keeps its position while rows above it change height, so reading older messages never jumps. This sentence makes the paragraph wrap across several lines in a typical window width.")
        }
        return parts.joined(separator: "\n\n")
    }

    private func rowView(_ entry: ChatDisplayItem, start: Bool, chat: ChatSession) -> some View {
        Group {
            switch entry {
            case .item(let item): itemView(item, chat: chat)
            case .tools(let id, let steps): ToolGroupView(id: id, steps: steps, chat: chat, folder: NSTemporaryDirectory())
            }
        }
        .padding(.top, start ? 28 : 0)
        .font(.syBody)
    }

    @ViewBuilder
    private func itemView(_ item: ChatItem, chat: ChatSession) -> some View {
        switch item {
        case .user(_, let text, let images): UserBubble(text: text, images: images, folder: NSTemporaryDirectory())
        case .text(let t): AssistantText(text: t)
        case .thinking(let t): ThinkingView(text: t)
        case .tool(let call): ToolCallView(call: call, chat: chat, folder: NSTemporaryDirectory())
        case .notice(_, let text, _): Text(text)
        }
    }

    struct Options {
        var targetLayout = false
        var visibility = false
        var observer = false
        var viewport = false
        var anchor = false
        var decorations = false

        static let full = Options(targetLayout: true, visibility: true, observer: true, viewport: true, anchor: true, decorations: true)
    }

    private struct LegacyList: View {
        let chat: ChatSession
        let options: Options
        let follow: ChatFollow
        let row: (ChatDisplayItem, Bool) -> AnyView

        var body: some View {
            ScrollViewReader { _ in
                let list = ScrollView {
                    let stack = LazyVStack(alignment: .leading, spacing: 14) {
                        let entries = chat.displayItems
                        let starts = ChatView.turnStarts(entries)
                        ForEach(entries) { entry in
                            let start = starts.contains(entry.id)
                            if options.decorations {
                                row(entry, start)
                                    .overlay(alignment: .topLeading) { if start { AgentTurnMark() } }
                                    .background { if entry.id == "none" { Color.red } }
                                    .id(entry.id)
                                    .transition(.rise)
                            } else {
                                row(entry, start).id(entry.id)
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    Group {
                        if options.targetLayout { stack.scrollTargetLayout() } else { stack }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                    .frame(maxWidth: 920)
                    .frame(maxWidth: .infinity)
                    .background { if options.observer { ChatScrollObserver(follow: follow) } }
                }
                Group {
                    if options.visibility { list.modifier(VisibleTopTracker(follow: follow)) } else { list }
                }
                .background {
                    if options.viewport {
                        GeometryReader { g in Color.clear.preference(key: ChatViewportKey.self, value: g.size.height) }
                    }
                }
                .modifier(OptionalAnchor(on: options.anchor))
                .onPreferenceChange(ChatViewportKey.self) { follow.viewportHeight = $0 }
            }
        }
    }

    private struct OptionalAnchor: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View {
            if on { content.modifier(InitialBottomAnchor()) } else { content }
        }
    }

    private func list(_ chat: ChatSession, _ options: Options, follow: ChatFollow) -> some View {
        LegacyList(chat: chat, options: options, follow: follow) { entry, start in
            AnyView(self.rowView(entry, start: start, chat: chat))
        }
    }

    private func window<V: View>(_ view: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        settle(0.6)
        return window
    }

    private func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        var best: NSScrollView?
        var stack = [view]
        while let v = stack.popLast() {
            if let s = v as? NSScrollView, let doc = s.documentView, doc.frame.height > (best?.documentView?.frame.height ?? 0) { best = s }
            stack.append(contentsOf: v.subviews)
        }
        return best
    }

    private func pump(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(mode: .default, before: Date())
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    private func report(_ name: String, _ samples: [Double]) {
        let sorted = samples.sorted()
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        let over8 = samples.filter { $0 > 8.3 }.count
        let over16 = samples.filter { $0 > 16.7 }.count
        print(String(format: "PERF %@ n=%d p50=%.2fms p90=%.2fms p99=%.2fms max=%.2fms >8.3ms=%d >16.7ms=%d total=%.0fms",
                     name, samples.count, pct(0.5), pct(0.9), pct(0.99), sorted.last ?? 0, over8, over16, samples.reduce(0, +)))
    }

    private func scrollRun(_ name: String, window: NSWindow) {
        guard let scroll = scrollView(in: window.contentView!) else { return XCTFail("no scroll view") }
        let clip = scroll.contentView
        let bottom = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(clip)
        settle(0.5)
        var first: [Double] = []
        var y = clip.bounds.minY
        for _ in 0..<400 {
            y = max(0, y - 40)
            let t0 = CACurrentMediaTime()
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            pump(window)
            first.append((CACurrentMediaTime() - t0) * 1000)
            if y == 0 { break }
        }
        report(name + " first-pass-up", first)
        var back: [Double] = []
        for _ in 0..<400 {
            let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
            y = min(maxY, y + 40)
            let t0 = CACurrentMediaTime()
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            pump(window)
            back.append((CACurrentMediaTime() - t0) * 1000)
            if y >= maxY { break }
        }
        report(name + " down", back)
        var again: [Double] = []
        for _ in 0..<400 {
            y = max(0, y - 40)
            let t0 = CACurrentMediaTime()
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            pump(window)
            again.append((CACurrentMediaTime() - t0) * 1000)
            if y == 0 { break }
        }
        report(name + " second-pass-up", again)
    }

    private func streamRun(_ name: String, window: NSWindow, text: ChatText) {
        var samples: [Double] = []
        for i in 0..<120 {
            let t0 = CACurrentMediaTime()
            text.text += i % 10 == 9 ? "\n\nNew paragraph \(i) starts here with some words. " : "more streamed words \(i) and a bit of `code` here. "
            pump(window)
            samples.append((CACurrentMediaTime() - t0) * 1000)
        }
        report(name + " stream", samples)
        print("PERF spikes " + samples.enumerated().filter { $0.element > 8.3 }.map { "\($0.offset):\(String(format: "%.1f", $0.element))" }.joined(separator: " "))
    }

    private func runScroll(_ name: String, _ options: Options) {
        let chat = makeChat()
        let follow = ChatFollow()
        let w = window(list(chat, options, follow: follow))
        follow.stick = false
        scrollRun(name, window: w)
        w.close()
    }

    func testScrollBare() { runScroll("bare", Options()) }
    func testScrollFull() { runScroll("full", .full) }
    func testScrollNoVisibility() { var o = Options.full; o.visibility = false; runScroll("full-no-visibility", o) }
    func testScrollNoObserver() { var o = Options.full; o.observer = false; runScroll("full-no-observer", o) }
    func testScrollNoTargetLayout() { var o = Options.full; o.targetLayout = false; o.visibility = false; runScroll("full-no-targetlayout", o) }
    func testScrollNoDecorations() { var o = Options.full; o.decorations = false; runScroll("full-no-decorations", o) }

    func testStreamingFull() {
        let chat = makeChat()
        let text = ChatText(id: "live", text: "Starting the answer. ")
        chat.items.append(.text(text))
        let follow = ChatFollow()
        let w = window(list(chat, .full, follow: follow))
        if let s = scrollView(in: w.contentView!) {
            let clip = s.contentView
            clip.scroll(to: NSPoint(x: 0, y: max(0, (s.documentView?.frame.height ?? 0) - clip.bounds.height)))
            s.reflectScrolledClipView(clip)
        }
        settle(0.5)
        streamRun("full", window: w, text: text)
        w.close()
    }

    // A window shaped like the app: a heavy sidebar next to the chat. Compares the chat
    // inline in the window's graph against the chat in its own ScrollIsland.
    private struct HeavySidebar: View {
        @State private var hover: Int?
        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(0..<160, id: \.self) { i in
                        HStack {
                            Circle().fill(LinearGradient(colors: [.purple, .blue], startPoint: .top, endPoint: .bottom)).frame(width: 10, height: 10)
                            VStack(alignment: .leading) {
                                Text("Session \(i) with a long-ish title").lineLimit(1)
                                Text("folder/path/\(i) · 3 min ago").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(hover == i ? Color.gray.opacity(0.2) : .clear))
                        .onHover { hover = $0 ? i : nil }
                        .help("Session \(i)")
                    }
                }
            }
            .frame(width: 300)
        }
    }

    private func runShell(_ name: String, island: Bool) {
        let chat = makeChat()
        let follow = ChatFollow()
        let content = list(chat, .full, follow: follow)
        let root = HStack(spacing: 0) {
            HeavySidebar()
            if island { ScrollIsland { content } } else { content }
        }
        let w = window(root)
        w.setContentSize(NSSize(width: 1300, height: 900))
        settle(0.4)
        follow.stick = false
        scrollRun(name, window: w)
        w.close()
    }

    func testShellInline() { runShell("shell-inline", island: false) }
    func testShellIsland() { runShell("shell-island", island: true) }

    // The app's window chrome: full-size content under a transparent titlebar with a
    // toolbar. Compared against a plain titled window to see what the chrome costs.
    private func chromeWindow<V: View>(_ view: V, fullSize: Bool, toolbar: Bool) -> NSWindow {
        var mask: NSWindow.StyleMask = [.titled, .resizable, .closable, .miniaturizable]
        if fullSize { mask.insert(.fullSizeContentView) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 900), styleMask: mask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if fullSize {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
        }
        if toolbar {
            let tb = NSToolbar(identifier: "perf")
            window.toolbar = tb
            window.toolbarStyle = .unified
        }
        window.contentView = NSHostingView(rootView: view)
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderFrontRegardless()
        settle(0.6)
        return window
    }

    private func runChrome(_ name: String, fullSize: Bool, toolbar: Bool, island: Bool = false) {
        let chat = makeChat()
        let follow = ChatFollow()
        let content = list(chat, .full, follow: follow)
        let root = HStack(spacing: 0) {
            HeavySidebar()
            if island { ScrollIsland { content } } else { content }
        }
        let w = chromeWindow(root, fullSize: fullSize, toolbar: toolbar)
        follow.stick = false
        scrollRun(name, window: w)
        w.close()
    }

    func testChromePlain() { runChrome("chrome-plain", fullSize: false, toolbar: false) }
    func testChromeFullSize() { runChrome("chrome-fullsize", fullSize: true, toolbar: false) }
    func testChromeFullSizeToolbar() { runChrome("chrome-fullsize-toolbar", fullSize: true, toolbar: true) }
    func testChromeFullSizeToolbarIsland() { runChrome("chrome-fullsize-toolbar-island", fullSize: true, toolbar: true, island: true) }
}
