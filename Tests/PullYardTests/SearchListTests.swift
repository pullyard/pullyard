import AppKit
import Observation
import SwiftUI
import XCTest
@testable import PullYard

/// Answers each GitHub request with the next queued body.
final class QueueProtocol: URLProtocol {
    nonisolated(unsafe) static var bodies: [String] = []
    nonisolated(unsafe) static var served = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.bodies.isEmpty ? "{}" : Self.bodies.removeFirst()
        Self.served += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class SearchListTests: XCTestCase {
    private var glass = Theme.glass
    private let query = "author:@me is:pr is:open archived:false"

    override func setUp() {
        glass = Theme.glass
        QueueProtocol.bodies = []
        QueueProtocol.served = 0
        SearchListModel.resetCache()
    }

    override func tearDown() {
        Theme.glass = glass
        SearchListModel.resetCache()
    }

    private func node(_ number: Int, _ state: String = "OPEN") -> String {
        """
        {"__typename":"PullRequest","number":\(number),"title":"PR","url":"https://github.com/o/r/pull/\(number)","prState":"\(state)","createdAt":"2026-12-01T00:00:00Z","updatedAt":"2026-12-01T00:00:00Z","repository":{"nameWithOwner":"o/r"}}
        """
    }

    private func page(_ nodes: [String], total: Int, next: String? = nil) -> String {
        """
        {"data":{"search":{"issueCount":\(total),"pageInfo":{"hasNextPage":\(next != nil),"endCursor":\(next.map { "\"\($0)\"" } ?? "null")},"nodes":[\(nodes.joined(separator: ","))]}}}
        """
    }

    private func refresh(_ model: SearchListModel, _ api: GitHubAPI) async {
        await model.load(api: api, account: "test", query: query, silent: true)
        XCTAssertNil(model.error)
    }

    func testMergedPullRequestLeavesTheListOnRefresh() async {
        QueueProtocol.bodies = [page([node(1), node(2)], total: 2), page([node(1)], total: 1)]
        let model = SearchListModel(rows: RowAppearTracker()), api = GitHubAPI(token: "t", protocolClasses: [QueueProtocol.self])
        await refresh(model, api)
        XCTAssertEqual(model.items.map(\.number), [1, 2])
        await refresh(model, api)
        XCTAssertEqual(model.items.map(\.number), [1])
        XCTAssertEqual(QueueProtocol.served, 2)
    }

    func testStaleSearchIndexDoesNotShowMergedAsOpen() async {
        QueueProtocol.bodies = [page([node(1), node(2, "MERGED"), node(3, "CLOSED")], total: 3)]
        let model = SearchListModel(rows: RowAppearTracker())
        await refresh(model, GitHubAPI(token: "t", protocolClasses: [QueueProtocol.self]))
        XCTAssertEqual(model.items.map(\.number), [1])
        XCTAssertEqual(model.total, 1)
    }

    func testLaterPagesAreReloadedWhenTheTotalShrinks() async {
        QueueProtocol.bodies = [
            page([node(1), node(2)], total: 5, next: "a"), page([node(3), node(4)], total: 5, next: "b"),
            page([node(1), node(2)], total: 4, next: "c"), page([node(4), node(5)], total: 4),
        ]
        let model = SearchListModel(rows: RowAppearTracker()), api = GitHubAPI(token: "t", protocolClasses: [QueueProtocol.self])
        await refresh(model, api)
        await model.loadMore(api: api)
        XCTAssertEqual(model.items.map(\.number), [1, 2, 3, 4])
        await refresh(model, api)
        XCTAssertEqual(model.items.map(\.number), [1, 2, 4, 5])
        XCTAssertFalse(model.hasMorePages)
    }

    func testMergedHereLeavesTheListAtOnce() async {
        QueueProtocol.bodies = [page([node(1), node(2)], total: 2)]
        let model = SearchListModel(rows: RowAppearTracker())
        await refresh(model, GitHubAPI(token: "t", protocolClasses: [QueueProtocol.self]))
        SearchListModel.forgetOpen("https://github.com/o/r/pull/2")
        model.dropClosed("https://github.com/o/r/pull/2")
        XCTAssertEqual(model.items.map(\.number), [1])
        XCTAssertEqual(model.total, 1)
        XCTAssertEqual(SearchListModel.cachedItems.map(\.number), [1])
    }

    private struct Row: Identifiable { let id: Int }
    @Observable @MainActor final class Selection { var id: Int? }

    private struct Rows: View {
        @Bindable var selection: Selection
        var body: some View {
            ColumnList(selection: $selection.id, items: (0..<3).map(Row.init), value: \.id) {
                ForEach((0..<3).map(Row.init)) { row in
                    Color.black.frame(height: 40).tag(row.id)
                        .glassListRow(selected: selection.id == row.id) { selection.id = row.id }
                }
            }
        }
    }

    private func hasTable(_ view: NSView) -> Bool {
        view is NSTableView || view.subviews.contains { hasTable($0) }
    }

    /// A click in a window that isn't key only activates it, so the test window says it is.
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    func testGlassListIsDrawnWithoutATableAndSelectsOnClick() async throws {
        Theme.glass = .regular
        try XCTSkipUnless(GlassChrome.isActive(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let selection = Selection()
        let host = NSHostingView(rootView: Rows(selection: selection))
        window.contentView = host
        window.orderFront(nil)
        window.becomeKey()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(hasTable(host))
        // Second row: 6 pt above the list, rows are 56 pt high.
        let point = NSPoint(x: 150, y: 300 - (6 + 56 + 28))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            window.sendEvent(try XCTUnwrap(event))
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(selection.id, 1)
        XCTAssertFalse(hasTable(host))
        window.close()
    }

    func testArrowKeysStayInsideTheList() {
        typealias L = ColumnList<Row, Int, EmptyView>
        XCTAssertEqual(L.next([5, 6, 7], from: 5, 1), 1)
        XCTAssertEqual(L.next([5, 6, 7], from: 7, 1), 2)
        XCTAssertEqual(L.next([5, 6, 7], from: 5, -1), 0)
        XCTAssertEqual(L.next([5, 6, 7], from: nil, 1), 0)
        XCTAssertNil(L.next([], from: nil, 1))
    }
}
