import AppKit
import Observation
import SwiftUI

@MainActor
final class MenuBarStatusItem: NSObject, NSPopoverDelegate {
    static let shared = MenuBarStatusItem()

    private weak var app: AppModel?
    private var item: NSStatusItem?
    private var popover: NSPopover?
    private var shownCount = -1
    private var shownWaiting = false
    private var dot: NSView?
    var openWindow: ((String) -> Void)?

    func attach(_ app: AppModel) {
        guard self.app !== app else { return }
        self.app = app
        observe()
    }

    func close() {
        popover?.performClose(nil)
    }

    private func observe() {
        guard let app else { return }
        let state = withObservationTracking {
            (show: app.showMenuBar, count: app.reviewRequestCount, waiting: app.claude.attentionCount > 0)
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observe() }
        }
        apply(show: state.show, count: state.count, waiting: state.waiting)
    }

    private func apply(show: Bool, count: Int, waiting: Bool) {
        guard show else {
            popover?.performClose(nil)
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            dot = nil
            shownCount = -1
            shownWaiting = false
            return
        }
        let item = self.item ?? makeItem()
        guard let button = item.button else { return }
        if count != shownCount {
            shownCount = count
            button.title = count > 0 ? "\(count)" : ""
            button.imagePosition = count > 0 ? .imageLeading : .imageOnly
        }
        if waiting != shownWaiting {
            shownWaiting = waiting
            showDot(waiting, on: button)
        }
        button.setAccessibilityLabel(waiting ? "PullYard, an agent is waiting for you" : "PullYard")
    }

    private func showDot(_ on: Bool, on button: NSStatusBarButton) {
        guard on else {
            dot?.removeFromSuperview()
            dot = nil
            return
        }
        let view = dot ?? {
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 6, height: 6))
            v.wantsLayer = true
            v.layer?.cornerRadius = 3
            v.layer?.backgroundColor = NSColor.syCoral.cgColor
            v.translatesAutoresizingMaskIntoConstraints = false
            return v
        }()
        dot = view
        guard view.superview == nil else { return }
        button.addSubview(view)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 6),
            view.heightAnchor.constraint(equalToConstant: 6),
            view.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 16),
            view.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
        ])
    }

    static func shipImage() -> NSImage {
        let renderer = ImageRenderer(content: ShipLineMark(size: 20, color: .black, lineWidth: 1.6).padding(.vertical, 1))
        renderer.scale = 2
        let image = renderer.nsImage ?? NSImage(systemSymbolName: "ferry", accessibilityDescription: "PullYard") ?? NSImage()
        image.isTemplate = true
        image.accessibilityDescription = "PullYard"
        return image
    }

    private func makeItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Self.shipImage()
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(toggle(_:))
            button.setAccessibilityLabel("PullYard")
        }
        self.item = item
        return item
    }

    @objc private func toggle(_ sender: NSStatusBarButton) {
        if let popover, popover.isShown {
            popover.performClose(sender)
            return
        }
        guard let app else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let host = NSHostingController(rootView: ThemedRoot { MenuBarView().environment(app) })
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        self.popover = popover
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }

    nonisolated func popoverDidClose(_ notification: Notification) {
        MainActor.assumeIsolated { popover = nil }
    }
}
