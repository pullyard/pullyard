import AppKit
import QuartzCore

/// Dev-only scroll benchmark that runs inside the real main window.
///
/// Enabled with `PULLYARD_AUTOSCROLL=1`. After a delay it picks a scroll view in the main
/// window, feeds it synthetic trackpad scroll events once per display refresh for a few
/// seconds, and logs frame cadence and main-thread busy time to
/// `~/Library/Logs/PullYard/scroll-perf.log`.
///
/// Environment:
/// - `PULLYARD_AUTOSCROLL_SECTION`  sidebar section storage key to open first (`claude`, `jira`, …)
/// - `PULLYARD_AUTOSCROLL_DELAY`    seconds before the first pass (default 8)
/// - `PULLYARD_AUTOSCROLL_SECONDS`  seconds per pass (default 5)
/// - `PULLYARD_AUTOSCROLL_TARGET`   `vertical` (default) or `horizontal`: picks the largest
///                                  scroll view that can scroll on that axis
/// - `PULLYARD_AUTOSCROLL_SPEED`    points per second (default 1200)
/// - `PULLYARD_AUTOSCROLL_PASSES`   comma list of experiments, run in order (default `base`):
///   `base`, `direct` (move the clip view, no events), `notoolbar`, `unmovable`,
///   `notracking` (remove every tracking area), `noinspector`, `nohover`, `nohelp`, `noedge`
/// - `PULLYARD_AUTOSCROLL_QUIT=1`   terminate when done
@MainActor
enum ScrollProbe {
    static let env = ProcessInfo.processInfo.environment
    static var isOn: Bool { env["PULLYARD_AUTOSCROLL"] == "1" }

    /// Suspects that SwiftUI code checks so a pass can switch them off at runtime.
    /// Plain statics (not observed): toggling them is followed by a forced window refresh.
    nonisolated(unsafe) static var disabled: Set<String> = []
    static func off(_ name: String) -> Bool { disabled.contains(name) }

    /// Launch-time A/B switches: `PULLYARD_EXPERIMENT=flatcard,nocolgrad`.
    static let experiments = Set((env["PULLYARD_EXPERIMENT"] ?? "").split(separator: ",").map(String.init))
    nonisolated static func experiment(_ name: String) -> Bool {
        MainActor.assumeIsolated { experiments.contains(name) }
    }

    private static var runner: Runner?

    static func start(app: AppModel) {
        guard isOn else { return }
        let delay = Double(env["PULLYARD_AUTOSCROLL_DELAY"] ?? "") ?? 8
        if let key = env["PULLYARD_AUTOSCROLL_SECTION"], let section = SidebarSection(storageKey: key) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { app.section = section }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let r = Runner()
            runner = r
            r.begin()
        }
    }

    static func log(_ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PullYard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("scroll-perf.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("[\(stamp)] \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
        print("SCROLLPROBE " + line)
    }

    @MainActor
    final class Runner: NSObject {
        private var passes: [String] = []
        private var window: NSWindow!
        private var scroll: NSScrollView!
        private var horizontal = false
        private var link: CADisplayLink?
        private var observer: CFRunLoopObserver?

        private var pass = ""
        private var passEnd: CFTimeInterval = 0
        private var lastTick: CFTimeInterval = 0
        private var direction: CGFloat = 1
        private var loggedEvent = false
        private var lastOrigin: NSPoint?
        private let route = ScrollProbe.env["PULLYARD_AUTOSCROLL_ROUTE"] ?? "window"
        private var stuck = 0
        private var began = false

        private var ticks: [Double] = []
        private var busy: [Double] = []
        private var moved: [Double] = []
        private var busyAccum: Double = 0
        private var wakeAt: CFTimeInterval = 0
        private var period: Double = 0
        private var undo: [() -> Void] = []

        func begin() {
            passes = (ScrollProbe.env["PULLYARD_AUTOSCROLL_PASSES"] ?? "base")
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            horizontal = ScrollProbe.env["PULLYARD_AUTOSCROLL_TARGET"] == "horizontal"
            guard let w = NSApp.windows.filter({ $0.isVisible && $0.contentView != nil && !($0 is NSPanel) })
                .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
                return finish("no visible window")
            }
            window = w
            w.makeKeyAndOrderFront(nil)
            NSApp.activate()
            guard let s = pickScrollView(in: w) else { return finish("no scrollable NSScrollView (\(horizontal ? "horizontal" : "vertical"))") }
            scroll = s
            installObserver()
            logContext()
            nextPass()
        }

        // MARK: Target

        private func allViews(_ root: NSView) -> [NSView] {
            var out: [NSView] = []
            var stack = [root]
            while let v = stack.popLast() {
                out.append(v)
                stack.append(contentsOf: v.subviews)
            }
            return out
        }

        private func rootView(_ w: NSWindow) -> NSView { w.contentView?.superview ?? w.contentView! }

        private func scrollable(_ s: NSScrollView) -> CGFloat {
            guard let doc = s.documentView, !s.isHiddenOrHasHiddenAncestor, s.window != nil else { return 0 }
            let vis = s.visibleRect
            guard vis.width > 50, vis.height > 50 else { return 0 }
            let overflow = horizontal ? doc.frame.width - s.contentView.bounds.width : doc.frame.height - s.contentView.bounds.height
            return overflow > 40 ? vis.width * vis.height : 0
        }

        private func pickScrollView(in w: NSWindow) -> NSScrollView? {
            allViews(rootView(w)).compactMap { $0 as? NSScrollView }
                .map { ($0, scrollable($0)) }.filter { $0.1 > 0 }
                .max(by: { $0.1 < $1.1 })?.0
        }

        private func logContext() {
            let views = allViews(rootView(window))
            let screen = window.screen
            let doc = scroll.documentView?.frame.size ?? .zero
            typealias BoolIMP = @convention(c) (AnyObject, Selector) -> Bool
            let sel = NSSelectorFromString("_canOptInToConcurrentScrolling")
            let concurrent = scroll.responds(to: sel) ? unsafeBitCast(class_getMethodImplementation(type(of: scroll!), sel), to: BoolIMP.self)(scroll, sel) : false
            ScrollProbe.log("concurrentScrolling=\(concurrent)")
            ScrollProbe.log(String(format: "context screen=%@ maxFPS=%d window=%.0fx%.0f views=%d textViews=%d scrollViews=%d trackingAreas=%d toolTipsViews=%d target=%@ vis=%.0fx%.0f doc=%.0fx%.0f axis=%@ passes=%@",
                                   screen?.localizedName ?? "?", screen?.maximumFramesPerSecond ?? 0,
                                   window.frame.width, window.frame.height, views.count,
                                   views.filter { $0 is NSTextView }.count,
                                   views.filter { $0 is NSScrollView }.count,
                                   views.reduce(0) { $0 + $1.trackingAreas.count },
                                   views.filter { $0.toolTip != nil }.count,
                                   String(describing: type(of: scroll!)),
                                   scroll.visibleRect.width, scroll.visibleRect.height, doc.width, doc.height,
                                   horizontal ? "horizontal" : "vertical", passes.joined(separator: ",")))
        }

        // MARK: Passes

        private func nextPass() {
            undo.forEach { $0() }
            undo.removeAll()
            ScrollProbe.disabled.removeAll()
            guard !passes.isEmpty else { return finish(nil) }
            pass = passes.removeFirst()
            apply(pass)
            // Let SwiftUI settle after an experiment flipped something.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
                if window.contentView.map({ !$0.isDescendant(of: rootView(window)) }) ?? true || scroll.window == nil {
                    scroll = pickScrollView(in: window) ?? scroll
                }
                startScrolling()
            }
        }

        private func apply(_ name: String) {
            switch name {
            case "notoolbar":
                if let t = window.toolbar, t.isVisible {
                    t.isVisible = false
                    undo.append { t.isVisible = true }
                }
            case "unmovable":
                let was = window.isMovable
                window.isMovable = false
                undo.append { [window] in window?.isMovable = was }
            case "notracking":
                var removed: [(NSView, NSTrackingArea)] = []
                for v in allViews(rootView(window)) {
                    for a in v.trackingAreas { v.removeTrackingArea(a); removed.append((v, a)) }
                }
                ScrollProbe.log("notracking removed=\(removed.count)")
                undo.append { removed.forEach { $0.0.addTrackingArea($0.1) } }
            case "cursor", "cursor-direct":
                // Park the real pointer over the scrolled content, as during a real trackpad
                // gesture, so hover tracking and tooltips run while rows move under it.
                let mainHeight = NSScreen.screens.first?.frame.height ?? 0
                let saved = NSEvent.mouseLocation
                let c = window.convertPoint(toScreen: scroll.convert(NSPoint(x: scroll.visibleRect.midX, y: scroll.visibleRect.midY), to: nil))
                CGWarpMouseCursorPosition(CGPoint(x: c.x, y: mainHeight - c.y))
                undo.append { CGWarpMouseCursorPosition(CGPoint(x: saved.x, y: mainHeight - saved.y)) }
            case "base", "direct": break
            default:
                // App-level suspects read through `ScrollProbe.off(_:)`.
                for part in name.split(separator: "+") { ScrollProbe.disabled.insert(String(part)) }
                AppModelRefresh.bump()
            }
        }

        private func startScrolling() {
            ticks.removeAll(); busy.removeAll(); moved.removeAll()
            stuck = 0; began = false; lastTick = 0; busyAccum = 0; lastOrigin = nil
            let seconds = Double(ScrollProbe.env["PULLYARD_AUTOSCROLL_SECONDS"] ?? "") ?? 5
            passEnd = CACurrentMediaTime() + seconds
            let clip = scroll.contentView
            let doc = scroll.documentView?.frame.size ?? .zero
            let pos = horizontal ? clip.bounds.minX : clip.bounds.minY
            let maxPos = horizontal ? doc.width - clip.bounds.width : doc.height - clip.bounds.height
            direction = maxPos - pos > pos ? 1 : -1
            let l = scroll.displayLink(target: self, selector: #selector(tick(_:)))
            l.add(to: .main, forMode: .common)
            link = l
            ScrollProbe.log("pass \(pass) start")
        }

        @objc private func tick(_ l: CADisplayLink) {
            let now = CACurrentMediaTime()
            period = l.targetTimestamp - l.timestamp
            if lastTick > 0 {
                ticks.append((now - lastTick) * 1000)
                busy.append(busyAccum + (wakeAt > 0 ? (now - wakeAt) * 1000 : 0))
            }
            busyAccum = 0
            if wakeAt > 0 { wakeAt = now }
            let dt = lastTick > 0 ? now - lastTick : period
            lastTick = now

            if now >= passEnd {
                l.invalidate()
                link = nil
                sendScroll(0, phase: .ended)
                report()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in nextPass() }
                return
            }

            let speed = CGFloat(Double(ScrollProbe.env["PULLYARD_AUTOSCROLL_SPEED"] ?? "") ?? 1200)
            let delta = speed * CGFloat(min(dt, 0.05)) * direction
            if pass.hasSuffix("direct") {
                let clip = scroll.contentView
                var p = clip.bounds.origin
                if horizontal { p.x += delta } else { p.y += delta }
                clip.scroll(to: scroll.contentView.constrainBoundsRect(NSRect(origin: p, size: clip.bounds.size)).origin)
                scroll.reflectScrolledClipView(clip)
            } else {
                sendScroll(delta, phase: began ? .changed : .began)
                began = true
            }
            // Responsive scrolling applies events asynchronously, so measure what moved since the
            // previous frame rather than across the send.
            let origin = scroll.contentView.bounds.origin
            let d = lastOrigin.map { horizontal ? origin.x - $0.x : origin.y - $0.y } ?? 1
            lastOrigin = origin
            moved.append(Double(abs(d)))
            if abs(d) < 0.5 {
                stuck += 1
                if stuck >= 6 {
                    direction = -direction
                    stuck = 0
                }
            } else {
                stuck = 0
            }
        }

        private enum Phase: Int64 { case began = 1, changed = 2, ended = 4 }

        /// A pixel-precise trackpad scroll delivered through `NSWindow.sendEvent`, so hit-testing,
        /// hover and drag-margin work happens exactly as with a real gesture.
        private func sendScroll(_ delta: CGFloat, phase: Phase) {
            var center = scroll.convert(NSPoint(x: scroll.visibleRect.midX, y: scroll.visibleRect.midY), to: nil)
            if ScrollProbe.env["PULLYARD_AUTOSCROLL_POINT"] == "top" {
                // Near the top edge of the scroll view (e.g. Jira column headers), away from nested scroll views.
                center.y = scroll.convert(scroll.bounds, to: nil).maxY - 40
            }
            let screenPoint = window.convertPoint(toScreen: center)
            let mainHeight = NSScreen.screens.first?.frame.height ?? 0
            let cgPoint = CGPoint(x: screenPoint.x, y: mainHeight - screenPoint.y)
            // Scroll events move content opposite to "natural" deltas: positive wheel delta = content
            // moves down (toward the top of the document) for vertical, right for horizontal.
            let wheel = Int32(-delta.rounded())
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: horizontal ? 2 : 1,
                                   wheel1: horizontal ? 0 : wheel, wheel2: horizontal ? wheel : 0, wheel3: 0) else { return }
            cg.location = cgPoint
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase.rawValue)
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            if horizontal {
                cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(-delta))
                cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(-delta))
            } else {
                cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(-delta))
                cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(-delta))
            }
            switch route {
            case "pid":
                // Through the window server back to ourselves.
                cg.postToPid(getpid())
            default:
                // A CGEvent made from scratch has no window, and NSEvent then reports its screen
                // location as `locationInWindow`. Place it so that value is the target point in
                // window coordinates, then hand it to the window: hit testing, hover and
                // drag-margin work run as they do for a real gesture.
                cg.location = CGPoint(x: center.x, y: mainHeight - center.y)
                guard let event = NSEvent(cgEvent: cg) else { return }
                if !loggedEvent {
                    loggedEvent = true
                    ScrollProbe.log(String(format: "event window=%@ loc=%.0f,%.0f dy=%.1f dx=%.1f precise=%d phase=%lu hit=%@",
                                           event.window.map { "\($0.windowNumber)" } ?? "nil",
                                           event.locationInWindow.x, event.locationInWindow.y,
                                           event.scrollingDeltaY, event.scrollingDeltaX,
                                           event.hasPreciseScrollingDeltas ? 1 : 0, event.phase.rawValue,
                                           window.contentView?.superview?.hitTest(event.locationInWindow).map { String(describing: type(of: $0)) } ?? "nil"))
                }
                if route == "view" { scroll.scrollWheel(with: event) } else { window.sendEvent(event) }
            }
        }

        // MARK: Measurement

        private func installObserver() {
            let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
            let obs = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let now = CACurrentMediaTime()
                    if activity == .afterWaiting {
                        self.wakeAt = now
                    } else if self.wakeAt > 0 {
                        self.busyAccum += (now - self.wakeAt) * 1000
                        self.wakeAt = 0
                    }
                }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            observer = obs
        }

        private func report() {
            func pct(_ a: [Double], _ p: Double) -> Double {
                let s = a.sorted()
                return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))]
            }
            let budget = period * 1000
            let late = ticks.filter { $0 > budget * 1.5 }.count
            let expected = ticks.reduce(0, +) / max(budget, 0.001)
            let dropped = max(0, expected - Double(ticks.count))
            let avgMove = moved.isEmpty ? 0 : moved.reduce(0, +) / Double(moved.count)
            ScrollProbe.log(String(format: "pass %@ frames=%d budget=%.2fms interval p50=%.2f p90=%.2f p99=%.2f max=%.2f late(>1.5x)=%d dropped≈%.0f (%.0f%%) | busy p50=%.2f p90=%.2f max=%.2f | move/frame=%.1fpt routed=%@",
                                   pass, ticks.count, budget,
                                   pct(ticks, 0.5), pct(ticks, 0.9), pct(ticks, 0.99), ticks.max() ?? 0, late,
                                   dropped, expected > 0 ? dropped / expected * 100 : 0,
                                   pct(busy, 0.5), pct(busy, 0.9), busy.max() ?? 0, avgMove,
                                   pass.hasSuffix("direct") ? "clip" : route))
        }

        private func finish(_ error: String?) {
            undo.forEach { $0() }
            undo.removeAll()
            ScrollProbe.disabled.removeAll()
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            ScrollProbe.log(error.map { "error: \($0)" } ?? "done")
            if ScrollProbe.env["PULLYARD_AUTOSCROLL_QUIT"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
            }
        }
    }
}

/// Observable tick that SwiftUI views read when they consult `ScrollProbe.off(_:)`,
/// so flipping a suspect between passes re-renders them.
@MainActor @Observable
final class AppModelRefresh {
    static let shared = AppModelRefresh()
    var generation = 0
    static func bump() { shared.generation += 1 }
}

