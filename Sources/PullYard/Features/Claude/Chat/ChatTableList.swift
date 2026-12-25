import AppKit
import SwiftUI

/// Prototype chat list on `NSTableView` (enabled with `PULLYARD_EXPERIMENT=tablechat`).
///
/// SwiftUI's `ScrollView` on macOS always scrolls on the main thread
/// (`NSScrollingBehaviorSingleThreadedVBL`): any main-thread frame over 8.3 ms is a dropped
/// frame at 120 Hz. An `NSScrollView` whose document is an `NSTableView` qualifies for AppKit's
/// concurrent (responsive) scrolling, where the gesture moves the content on a separate thread,
/// like a browser compositor. Rows stay the existing SwiftUI views, one `NSHostingView` per cell.
///
/// Heights are measured once per row and width, then each row reports its own height changes
/// (streaming text, expanding tools) so only that row is re-laid out.
struct ChatTableList: NSViewRepresentable {
    let tab: ClaudeTab
    let chat: ChatSession
    let entries: [ChatDisplayItem]
    let starts: Set<String>
    var highlight: String?
    let controller: ChatTableController

    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.font) private var font
    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = ChatTable()
        let column = NSTableColumn(identifier: .init("chat"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.backgroundColor = .clear
        table.focusRingType = .none
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsEmptySelection = true
        table.dataSource = context.coordinator
        table.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        context.coordinator.attach(table: table, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let env = Coordinator.Env(tab: tab, chat: chat, app: app, colorScheme: colorScheme, font: font, openURL: openURL, locale: locale)
        context.coordinator.controller = controller
        controller.coordinator = context.coordinator
        var rows: [Coordinator.Row] = entries.map { .entry($0, start: starts.contains($0.id), highlighted: $0.id == highlight) }
        rows.append(.footer)
        context.coordinator.update(rows: rows, env: env)
    }

    final class ChatTable: NSTableView {
        override var acceptsFirstResponder: Bool { false }

        /// Prepare rows two screens above and below the visible area, so a fast flick scrolls
        /// through cells that already exist instead of waiting for the main thread to build them.
        static let overdrawScreens = CGFloat(Double(ProcessInfo.processInfo.environment["PULLYARD_CHAT_OVERDRAW"] ?? "") ?? 6)

        override func prepareContent(in rect: NSRect) {
            // Keep rows built far beyond the viewport (most chats end up fully built, like the
            // board) so fast flicks scroll through ready layers instead of creating rows on the
            // main thread mid-gesture.
            let extra = (enclosingScrollView?.contentView.bounds.height ?? rect.height) * Self.overdrawScreens
            super.prepareContent(in: rect.insetBy(dx: 0, dy: -extra).intersection(bounds))
        }
        override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, ChatScrollDriver {
        enum Row {
            case entry(ChatDisplayItem, start: Bool, highlighted: Bool)
            case footer

            var id: String {
                switch self {
                case .entry(let e, _, _): return e.id
                case .footer: return "#footer"
                }
            }
        }

        struct Env {
            let tab: ClaudeTab
            let chat: ChatSession
            let app: AppModel
            let colorScheme: ColorScheme
            let font: Font?
            let openURL: OpenURLAction
            let locale: Locale
        }

        weak var controller: ChatTableController?
        private weak var table: NSTableView?
        private weak var scroll: NSScrollView?
        private var rows: [Row] = []
        private var env: Env?
        private var heights: [String: CGFloat] = [:]
        private var width: CGFloat = 0
        private var pendingHeights: [String: CGFloat] = [:]
        private var flushScheduled = false
        private var didInitialScroll = false
        private var lastTabID: UUID?
        private let measurer = NSHostingController(rootView: AnyView(EmptyView()))
        private static func cellID(_ row: Row) -> NSUserInterfaceItemIdentifier {
            switch row {
            case .footer: return .init("chat.footer")
            case .entry(.tools, _, _): return .init("chat.tools")
            case .entry(.item(let item), _, _):
                switch item {
                case .user: return .init("chat.user")
                case .text: return .init("chat.text")
                case .thinking: return .init("chat.thinking")
                case .tool: return .init("chat.tool")
                case .notice: return .init("chat.notice")
                }
            }
        }

        func attach(table: NSTableView, scroll: NSScrollView) {
            self.table = table
            self.scroll = scroll
            scroll.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipScrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            NotificationCenter.default.addObserver(self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            NotificationCenter.default.addObserver(self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }

        /// True from the first event of a scroll gesture until its momentum ends. While it is set,
        /// row height corrections wait: changing row heights (and re-anchoring the clip view from
        /// the main thread) mid-gesture fights AppKit's concurrent scrolling and shows as judder.
        private var liveScrolling = false

        @objc private func liveScrollStarted() { liveScrolling = true }

        @objc private func liveScrollEnded() {
            liveScrolling = false
            if !pendingHeights.isEmpty { flushHeights() }
        }

        @objc private func clipScrolled() {
            let bottom = isAtBottom
            if controller?.atBottom != bottom { controller?.atBottom = bottom }
        }

        /// Scrolls so the row for `id` (a chat item, or a tool group containing it) is centred.
        func scroll(to id: String) {
            guard let table, let scroll else { return }
            guard let index = rows.firstIndex(where: { row in
                guard case .entry(let entry, _, _) = row else { return false }
                if entry.id == id { return true }
                if case .tools(_, let steps) = entry { return steps.contains { $0.id == id } }
                return false
            }) else { return }
            let rect = table.rect(ofRow: index)
            let clip = scroll.contentView
            let maxY = max(0, table.frame.height - clip.bounds.height)
            let y = min(maxY, max(0, rect.midY - clip.bounds.height / 2))
            animateClip(to: y)
        }

        func scrollToBottomAnimated() {
            guard let table, let scroll else { return }
            animateClip(to: max(0, table.frame.height - scroll.contentView.bounds.height))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.scrollToBottomSoon() }
        }

        private func animateClip(to y: CGFloat) {
            guard let scroll else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Motion.reduced ? 0 : 0.35
                ctx.allowsImplicitAnimation = true
                scroll.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
            } completionHandler: {
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }

        /// Runs `change`, then restores the first visible row to the same on-screen position, so
        /// rows above the viewport changing height never move what the user is reading.
        private func keepingVisibleRow(_ change: () -> Void) {
            guard let table, let scroll else { return change() }
            let clip = scroll.contentView
            let anchor = table.row(at: NSPoint(x: 1, y: clip.bounds.minY + 1))
            guard anchor >= 0 else { return change() }
            let offset = clip.bounds.minY - table.rect(ofRow: anchor).minY
            change()
            let y = table.rect(ofRow: anchor).minY + offset
            if abs(y - clip.bounds.minY) > 0.5 {
                clip.setBoundsOrigin(NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(clip)
            }
        }

        // MARK: Updates

        func update(rows newRows: [Row], env: Env) {
            self.env = env
            guard let table else { return }
            if lastTabID != env.tab.id {
                lastTabID = env.tab.id
                heights.removeAll()
                didInitialScroll = false
                rows = newRows
                table.reloadData()
                scrollToBottomSoon()
                return
            }
            let oldIDs = rows.map(\.id)
            let newIDs = newRows.map(\.id)
            let follow = isAtBottom
            if oldIDs == newIDs {
                rows = newRows
                refreshVisibleCells()
            } else if newIDs.count > oldIDs.count, Array(newIDs.prefix(oldIDs.count - 1)) == Array(oldIDs.dropLast()) {
                // Appended before the footer (the common streaming case).
                rows = newRows
                let start = oldIDs.count - 1
                let added = IndexSet(integersIn: start..<(newIDs.count - 1))
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    table.insertRows(at: added, withAnimation: [])
                }
                refreshVisibleCells()
            } else {
                rows = newRows
                table.reloadData()
            }
            if follow || !didInitialScroll { scrollToBottomSoon() }
        }

        private func refreshVisibleCells() {
            guard let table else { return }
            let visible = table.rows(in: table.visibleRect)
            for i in visible.location..<(visible.location + visible.length) where i < rows.count {
                if let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? NSHostingView<AnyView> {
                    cell.rootView = cellView(rows[i], index: i)
                }
            }
        }

        @objc private func clipResized() {
            guard let scroll, let table else { return }
            let w = scroll.contentView.bounds.width
            guard abs(w - width) > 0.5 else { return }
            width = w
            heights.removeAll()
            guard !rows.isEmpty else { return }
            let follow = isAtBottom
            let apply = {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<self.rows.count))
                }
            }
            if follow { apply(); scrollToBottomSoon() } else { keepingVisibleRow(apply) }
        }

        // MARK: Scrolling

        private var isAtBottom: Bool {
            guard let scroll, let doc = scroll.documentView else { return true }
            return scroll.contentView.bounds.maxY >= doc.frame.height - 60
        }

        private func scrollToBottomSoon() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let table = self.table, !self.rows.isEmpty else { return }
                table.scrollRowToVisible(self.rows.count - 1)
                self.didInitialScroll = true
            }
        }

        // MARK: Heights

        private func reportHeight(_ id: String, _ h: CGFloat) {
            guard h > 0, abs((heights[id] ?? -1) - h) > 0.5 else { return }
            pendingHeights[id] = h
            guard !flushScheduled, !liveScrolling else { return }
            flushScheduled = true
            DispatchQueue.main.async { [weak self] in self?.flushHeights() }
        }

        private func flushHeights() {
            flushScheduled = false
            guard let table, !pendingHeights.isEmpty, !liveScrolling else { return }
            let follow = isAtBottom
            var changed = IndexSet()
            for (id, h) in pendingHeights {
                heights[id] = h
                if let i = rows.firstIndex(where: { $0.id == id }) { changed.insert(i) }
            }
            pendingHeights.removeAll()
            guard !changed.isEmpty else { return }
            let apply = {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    table.noteHeightOfRows(withIndexesChanged: changed)
                }
            }
            if follow { apply(); scrollToBottomSoon() } else { keepingVisibleRow(apply) }
        }

        private func measure(_ row: Row, index: Int) -> CGFloat {
            if let h = heights[row.id] { return h }
            let w = width > 0 ? width : (scroll?.contentView.bounds.width ?? 800)
            measurer.rootView = AnyView(content(row, index: index, measuring: true))
            let h = max(1, measurer.sizeThatFits(in: CGSize(width: w, height: .greatestFiniteMagnitude)).height)
            heights[row.id] = h
            return h
        }

        // MARK: Table

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            measure(rows[row], index: row)
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let view: NSHostingView<AnyView>
            let id = Self.cellID(rows[row])
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSHostingView<AnyView> {
                view = reused
                view.rootView = cellView(rows[row], index: row)
            } else {
                view = NSHostingView(rootView: cellView(rows[row], index: row))
                view.identifier = id
                view.sizingOptions = []
            }
            return view
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        // MARK: Cells

        private func cellView(_ row: Row, index: Int) -> AnyView {
            let id = row.id
            return AnyView(
                content(row, index: index, measuring: false)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] h in
                        self?.reportHeight(id, h)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
            )
        }

        @ViewBuilder
        private func content(_ row: Row, index: Int, measuring: Bool) -> some View {
            if let env {
                Group {
                    switch row {
                    case .entry(let entry, let start, let highlighted):
                        Group {
                            switch entry {
                            case .item(let item):
                                ChatItemView(item: item, chat: env.chat, folder: env.tab.folder)
                            case .tools(let id, let steps):
                                ToolGroupView(id: id, steps: steps, chat: env.chat, folder: env.tab.folder)
                            }
                        }
                        .padding(.top, start ? 28 : 0)
                        .overlay(alignment: .topLeading) { if start { AgentTurnMark() } }
                        .background {
                            if highlighted {
                                RoundedRectangle(cornerRadius: 10).fill(Color.syAccent.opacity(0.12)).padding(-8)
                            }
                        }
                        .padding(.top, index == 0 ? 20 : 0)
                        .padding(.bottom, 14)
                    case .footer:
                        ChatTableFooter(tab: env.tab, chat: env.chat)
                    }
                }
                .padding(.horizontal, 28)
                .frame(maxWidth: 920, alignment: .leading)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .environment(env.app)
                .font(env.font ?? .syBody)
                .environment(\.colorScheme, env.colorScheme)
                .environment(\.openURL, env.openURL)
                .environment(\.locale, env.locale)
            }
        }
    }
}

private struct ChatTableFooter: View {
    @Environment(AppModel.self) private var app
    let tab: ClaudeTab
    let chat: ChatSession

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let url = chat.createdPR { CreatedPRCard(url: url) }
            if chat.busy { WorkingIndicator(chat: chat) }
            if chat.budgetPaused { BudgetPausedBanner(chat: chat) }
            if let e = chat.lastError {
                ErrorBanner(text: e, retry: { app.claude.restart(tab) }, reconnect: { app.claude.reconnect(tab) })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 20)
    }
}

/// Bridge between `ChatView` and the table: scroll commands in, "at bottom" state out.
@MainActor @Observable
final class ChatTableController {
    var atBottom = true
    @ObservationIgnored weak var coordinator: (any ChatScrollDriver)?

    /// Space covered by floating glass chrome (top panel, composer). Not observed: setting it
    /// pushes straight to the transcript without re-running any view body.
    @ObservationIgnored private(set) var insets = EdgeInsets()

    func scroll(to id: String) { coordinator?.scroll(to: id) }
    func scrollToBottom() { coordinator?.scrollToBottomAnimated() }

    func setInsets(top: CGFloat, bottom: CGFloat) {
        guard insets.top != top || insets.bottom != bottom else { return }
        insets = EdgeInsets(top: top, leading: 0, bottom: bottom, trailing: 0)
        coordinator?.setInsets(top: top, bottom: bottom)
    }
}

/// "Jump to latest" for the table chat: shown while the user has scrolled away from the end.
struct ChatTableJumpToLatest: View {
    let controller: ChatTableController
    let chat: ChatSession
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var awayCount: Int?

    var body: some View {
        ZStack {
            if !controller.atBottom, !chat.items.isEmpty {
                JumpToLatestButton(newCount: max(0, chat.items.count - (awayCount ?? chat.items.count))) {
                    controller.scrollToBottom()
                }
                // Glass: 12 pt above the top strip / composer (the caller pads by their height).
                .padding(.bottom, GlassChrome.isActive(reduceTransparency: reduceTransparency) ? 12 : 16)
                .transition(Motion.reduced ? .opacity : .asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.6)).combined(with: .offset(y: 14)),
                    removal: .opacity.combined(with: .scale(scale: 0.85)).combined(with: .offset(y: 10))
                ))
            }
        }
        .animation(Motion.reduced ? nil : Motion.curve(0.42), value: controller.atBottom)
        .onChange(of: controller.atBottom) { _, bottom in awayCount = bottom ? nil : chat.items.count }
    }
}
