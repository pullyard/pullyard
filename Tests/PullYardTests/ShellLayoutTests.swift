import SwiftUI
import WebKit
import XCTest
@testable import PullYard

@MainActor
final class ShellLayoutTests: XCTestCase {
    private func resolve(_ window: CGFloat, sidebar: CGFloat = 224, list: CGFloat = 300, showsList: Bool = true, hidden: Bool = false, glass: Bool = true, inspector: Bool = false) -> ShellLayout {
        ShellLayout.resolve(.init(window: window, sidebar: sidebar, list: list, showsList: showsList, hidden: hidden, glass: glass, inspector: inspector))
    }

    func testContentFitsAtEveryAllowedWidth() {
        for glass in [true, false] {
            for inspector in [true, false] {
                for hidden in [true, false] {
                    for showsList in [true, false] {
                        for sidebar in [100, 180, 224, 320, 900] as [CGFloat] {
                            for list in [100, 280, 300, 560, 2000] as [CGFloat] {
                                for window in stride(from: CGFloat(960), through: 2600, by: 7) {
                                    let plan = resolve(window, sidebar: sidebar, list: list, showsList: showsList, hidden: hidden, glass: glass, inspector: inspector)
                                    let need = ShellLayout.detailMinimum(inspector: inspector, glass: glass)
                                    XCTAssertGreaterThanOrEqual(plan.detail, need, "\(window) glass \(glass) inspector \(inspector) hidden \(hidden) list \(showsList) \(sidebar)/\(list)")
                                    let outer: CGFloat = glass ? 24 : 0
                                    XCTAssertEqual((hidden ? 0 : plan.columns) + plan.detail + outer, window, accuracy: 0.01)
                                    let panel = InspectorLayout.width(stored: 900, available: plan.detail, glass: glass)
                                    if inspector { XCTAssertGreaterThanOrEqual(plan.detail - panel - InspectorLayout.gap(glass: glass), ShellLayout.detailMin) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testStoredWidthsReturnWhenThereIsRoom() {
        let plan = resolve(2000, sidebar: 320, list: 560)
        XCTAssertEqual(plan.sidebar, 320)
        XCTAssertEqual(plan.list, 560)
        XCTAssertFalse(plan.compact)
    }

    func testListShrinksBeforeTheSidebar() {
        let plan = resolve(1280, sidebar: 320, list: 560)
        XCTAssertEqual(plan.sidebar, 320)
        XCTAssertEqual(plan.list, 1280 - 24 - 420 - 320)
        let tighter = resolve(1190, sidebar: 320, list: 560, inspector: false)
        XCTAssertEqual(tighter.sidebar, 320)
        XCTAssertEqual(tighter.list, 1190 - 24 - 420 - 320)
    }

    func testSidebarBecomesARailThenTheListCollapses() {
        XCTAssertFalse(resolve(1200, inspector: true).compact)
        XCTAssertTrue(resolve(1190, inspector: true).compact)
        XCTAssertFalse(resolve(1076, inspector: true).listCollapsed)
        XCTAssertEqual(resolve(1076, inspector: true).list, 280)
        XCTAssertTrue(resolve(1075, inspector: true).listCollapsed)
        XCTAssertEqual(resolve(1075, inspector: true).list, 0)
        XCTAssertFalse(resolve(960).listCollapsed)
    }

    func testDragLimitsKeepTheDetailUsable() {
        let plan = resolve(1300, sidebar: 200, list: 300)
        XCTAssertGreaterThanOrEqual(resolve(1300, sidebar: plan.sidebarLimit, list: 300).detail, ShellLayout.detailMin)
        XCTAssertGreaterThanOrEqual(resolve(1300, sidebar: 200, list: plan.listLimit).detail, ShellLayout.detailMin)
    }

    func testUnmeasuredWindowUsesStoredWidths() {
        let plan = resolve(0, sidebar: 240, list: 400)
        XCTAssertEqual(plan.sidebar, 240)
        XCTAssertEqual(plan.list, 400)
        XCTAssertFalse(plan.compact)
    }

    func testAWideHiddenLayerDoesNotStretchTheVisibleOne() {
        var seen: CGFloat = 0
        let root = HStack(spacing: 0) {
            Color.clear.frame(width: 200)
            ZStack {
                WindowRootFrame(minWidth: 0, minHeight: 0) { GeometryReader { geo in Color.clear.onAppear { seen = geo.size.width }.onChange(of: geo.size.width) { _, w in seen = w } } }
                WindowRootFrame(minWidth: 0, minHeight: 0) { Color.clear.frame(width: 1100) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for width in [1000, 700, 1200] as [CGFloat] {
            window.setContentSize(NSSize(width: width, height: 400))
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(seen, width - 200, accuracy: 0.5)
        }
        window.close()
    }

    func testGlassPillKeepsItsCornersOutsideTheCell() throws {
        let host = NSHostingView(rootView: Color.clear.frame(width: 148, height: 31)
            .background { GlassSidebarPill().padding(.horizontal, -8) })
        let outer = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 31))
        host.frame = NSRect(x: 16, y: 0, width: 148, height: 31)
        outer.addSubview(host)
        let window = NSWindow(contentRect: outer.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = outer
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let rep = try XCTUnwrap(outer.bitmapImageRepForCachingDisplay(in: outer.bounds))
        outer.cacheDisplay(in: outer.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / 180
        func alpha(_ x: CGFloat, _ y: CGFloat) -> CGFloat { rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.alphaComponent ?? 0 }
        XCTAssertGreaterThan(alpha(10, 15), 0.03)
        XCTAssertGreaterThan(alpha(170, 15), 0.03)
        XCTAssertLessThan(alpha(8.5, 0.5), 0.03)
        XCTAssertLessThan(alpha(4, 15), 0.03)
        window.close()
    }
}

@MainActor
final class EdgeRevealTests: XCTestCase {
    func testStripsAreMirrored() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let left = EdgeRevealRule.stripRect(edge: .leading, in: bounds)
        let right = EdgeRevealRule.stripRect(edge: .trailing, in: bounds)
        XCTAssertEqual(left.minX, 0)
        XCTAssertEqual(right.maxX, 1000)
        XCTAssertEqual(left.width, right.width)
    }

    func testRevealWaitsForAFreePointer() {
        XCTAssertTrue(EdgeRevealRule.reveals(shown: false, pressedButtons: 0, inStrip: true, onScroller: false))
        XCTAssertFalse(EdgeRevealRule.reveals(shown: false, pressedButtons: 1, inStrip: true, onScroller: false))
        XCTAssertFalse(EdgeRevealRule.reveals(shown: false, pressedButtons: 0, inStrip: false, onScroller: false))
        XCTAssertFalse(EdgeRevealRule.reveals(shown: false, pressedButtons: 0, inStrip: true, onScroller: true))
        XCTAssertFalse(EdgeRevealRule.reveals(shown: true, pressedButtons: 0, inStrip: true, onScroller: false))
    }

    func testScrollerInUseBlocksTheReveal() {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        let edge = NSPoint(x: 298, y: 100), middle = NSPoint(x: 150, y: 100)
        XCTAssertTrue(EdgeRevealRule.isOnScroller(web, windowPoint: edge, style: .legacy, sinceScroll: 100))
        XCTAssertFalse(EdgeRevealRule.isOnScroller(web, windowPoint: middle, style: .legacy, sinceScroll: 100))
        XCTAssertTrue(EdgeRevealRule.isOnScroller(web, windowPoint: edge, style: .overlay, sinceScroll: 0.2))
        XCTAssertFalse(EdgeRevealRule.isOnScroller(web, windowPoint: edge, style: .overlay, sinceScroll: 100))
        XCTAssertFalse(EdgeRevealRule.isOnScroller(NSView(), windowPoint: edge, style: .legacy, sinceScroll: 0))
        window.close()
    }

    func testTrailingStripReachesTheWindowEdgeThroughTheGutter() throws {
        let root = Color.clear
            .edgeReveal(.trailing, enabled: true, width: 300, outset: 12) { Color.red }
            .padding(EdgeInsets(top: 0, leading: 12, bottom: 12, trailing: 12))
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        func find(_ v: NSView) -> NSView? {
            if String(describing: type(of: v)).contains("EdgeProbeView") { return v }
            return v.subviews.lazy.compactMap(find).first
        }
        let probe = try XCTUnwrap(find(host))
        let frame = probe.convert(probe.bounds, to: nil)
        XCTAssertEqual(frame.maxX, 800, accuracy: 0.5)
        XCTAssertEqual(frame.minY, 0, accuracy: 0.5)
        XCTAssertNil(probe.hitTest(NSPoint(x: frame.midX, y: frame.midY)))
        window.close()
    }
}
