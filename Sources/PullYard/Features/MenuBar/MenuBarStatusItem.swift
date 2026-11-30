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
            (show: app.showMenuBar, count: app.reviewRequestCount)
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observe() }
        }
        apply(show: state.show, count: state.count)
    }

    private func apply(show: Bool, count: Int) {
        guard show else {
            popover?.performClose(nil)
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            shownCount = -1
            return
        }
        let item = self.item ?? makeItem()
        guard count != shownCount, let button = item.button else { return }
        shownCount = count
        button.title = count > 0 ? "\(count)" : ""
        button.imagePosition = count > 0 ? .imageLeading : .imageOnly
    }

    private func makeItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "ferry", accessibilityDescription: "PullYard")
            image?.isTemplate = true
            button.image = image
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
