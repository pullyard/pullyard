import AppKit
import Foundation

@MainActor
enum StarAsk {
    static let askedKey = "ask.githubStar"
    static let repoURL = "https://github.com/pullyard/pullyard"

    static var asked: Bool { UserDefaults.standard.bool(forKey: askedKey) }

    private static var scheduled = false

    static func offer(after app: AppModel) {
        guard !asked, !scheduled, !Demo.isOn else { return }
        scheduled = true
        let serial = app.toastSerial
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5.6))
            scheduled = false
            guard !asked, app.toast == nil, app.toastSerial == serial, NSApp.isActive else { return }
            UserDefaults.standard.set(true, forKey: askedKey)
            app.showToast("If PullYard saves you time, a star on GitHub helps others find it", kind: .ask, action: ToastAction(title: "Star on GitHub") {
                openInBrowser(repoURL)
            })
        }
    }
}
