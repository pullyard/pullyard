import AppKit
import SwiftUI
import XCTest
@testable import PullYard

/// Answers each GitHub request with the next queued body.
private final class QueueProtocol: URLProtocol {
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

    private struct Rows: View {
        var body: some View {
            List(selection: .constant(Optional(1))) {
                ForEach(0..<3, id: \.self) { Text("\($0)").tag($0).glassListRow(selected: $0 == 1) }
            }
        }
    }

    private func table(in view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap { self.table(in: $0) }.first
    }

    func testNativeHighlightStaysOffInAGlassList() async throws {
        Theme.glass = .regular
        try XCTSkipUnless(GlassChrome.isActive(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Rows())
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        let list = try XCTUnwrap(table(in: host))
        XCTAssertEqual(list.selectionHighlightStyle, .none)
        list.selectionHighlightStyle = .regular
        XCTAssertEqual(list.selectionHighlightStyle, .none)
        window.close()
    }
}
