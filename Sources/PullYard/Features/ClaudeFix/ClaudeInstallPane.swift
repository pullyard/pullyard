import AppKit
import SwiftUI

struct ClaudeMissingRow: View {
    let install: () -> Void
    let checked: () -> Void
    @State private var notFound = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.syAmber)
            VStack(alignment: .leading, spacing: 1) {
                Text("Claude Code isn’t installed on this Mac").font(.syCallout.weight(.medium)).foregroundStyle(Color.syText)
                Text(notFound ? "Still not found. Finish the install, then check again." : "Install it in the built-in terminal. Your prompt stays here.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            }
            Spacer()
            Button("Check again") {
                if ClaudeLauncher.claudeBinary != nil {
                    notFound = false
                    checked()
                } else {
                    notFound = true
                }
            }
            .controlSize(.small)
            Button("Install…", action: install)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(Color.syAgentFill)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .card(radius: 8, fill: Color.syAmber.opacity(0.08))
    }
}

struct ClaudeInstallPane: View {
    let onBack: () -> Void
    let onInstalled: () -> Void
    @State private var terminal = SetupTerminal()
    @State private var notFound = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(systemImage: "terminal", color: .syCoral, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Install Claude Code").font(.syHeadline).foregroundStyle(Color.syText)
                    Text("The official install command is typed in below. Read it, then press Return in the terminal to run it. PullYard won’t run it for you.")
                        .font(.syCallout)
                        .foregroundStyle(Color.syMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            SetupTerminalHost(terminal: terminal.view)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.syLine))
            HStack(spacing: 10) {
                Button("Back to the prompt", action: onBack)
                Button("Docs") { openInBrowser("https://code.claude.com/docs/en/setup") }
                    .buttonStyle(.link)
                Spacer()
                if notFound {
                    Text("Not found yet. Wait for the install to finish.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                }
                Button("Check again") {
                    if ClaudeLauncher.claudeBinary != nil {
                        Task { await ClaudeAccountStore.shared.refresh(force: true) }
                        onInstalled()
                    } else {
                        notFound = true
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.syAgentFill)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .onAppear { terminal.start(prefill: ClaudeAuthView.installCommand) }
        .onDisappear { terminal.stop() }
    }
}

@MainActor
final class SetupTerminal {
    let view: ClaudeTerminalView
    private var started = false
    private var prefillTask: Task<Void, Never>?

    init() {
        view = ClaudeTerminalView(frame: NSRect(x: 0, y: 0, width: 700, height: 360))
        view.font = NSFont.monospacedSystemFont(ofSize: TextZoom.shared.size(12.5), weight: .regular)
        view.optionAsMetaKey = false
        view.applyAppearance()
    }

    func start(prefill: String) {
        guard !started else { return }
        started = true
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "/bin/zsh"
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        for key in env.keys where key == "PULLYARD_TOKEN" || key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") {
            env.removeValue(forKey: key)
        }
        let began = Date()
        view.startProcess(
            executable: shell,
            args: ["-l"],
            environment: env.map { "\($0.key)=\($0.value)" },
            execName: "-" + (shell as NSString).lastPathComponent,
            currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        prefillTask = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                if self.view.lastOutput > began { break }
            }
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.view.send(txt: prefill)
        }
    }

    func stop() {
        prefillTask?.cancel()
        guard started else { return }
        view.terminate()
    }
}

struct SetupTerminalHost: NSViewRepresentable {
    let terminal: ClaudeTerminalView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        terminal.removeFromSuperview()
        terminal.frame = container.bounds
        terminal.autoresizingMask = [.width, .height]
        container.addSubview(terminal)
        DispatchQueue.main.async { terminal.window?.makeFirstResponder(terminal) }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {}
}
