import ServiceManagement
import SwiftUI

@Observable
@MainActor
final class LaunchAtLogin {
    static let shared = LaunchAtLogin()

    private(set) var status: SMAppService.Status = SMAppService.mainApp.status
    private(set) var error: String?

    var enabled: Bool { status == .enabled }
    var needsApproval: Bool { status == .requiresApproval }

    private init() {}

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func set(_ on: Bool) {
        error = nil
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            self.error = on ? "Couldn’t add PullYard to Login Items. \(error.localizedDescription)" : "Couldn’t remove PullYard from Login Items. \(error.localizedDescription)"
        }
        refresh()
        if on, needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

struct LaunchAtLoginToggle: View {
    var title = "Open PullYard at login"
    @State private var login = LaunchAtLogin.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(title, isOn: Binding(get: { login.enabled || login.needsApproval }, set: { login.set($0) }))
            LaunchAtLoginNote()
        }
        .onAppear { login.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login.refresh() }
    }
}

struct LaunchAtLoginNote: View {
    @State private var login = LaunchAtLogin.shared

    var body: some View {
        if login.needsApproval {
            HStack(spacing: 8) {
                Text("macOS needs your OK. Turn PullYard on in Login Items.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                Button("Open Login Items…") { login.openLoginItems() }
                    .buttonStyle(.link)
                    .font(.syCaption)
            }
        } else if let error = login.error {
            Text(error)
                .font(.syCaption)
                .foregroundStyle(Color.syRed)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Review requests and agent results reach you even before you open the window.")
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
        }
    }
}
