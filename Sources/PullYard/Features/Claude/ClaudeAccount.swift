import AppKit
import SwiftUI

struct ClaudeAccountInfo {
    let email: String?
    let orgName: String?
    let subscription: String?
    let method: String?
    let provider: String?
}

enum ClaudeLoginMethod: String, CaseIterable, Identifiable {
    case claudeai, console, sso
    var id: String { rawValue }

    var title: String {
        switch self {
        case .claudeai: return "Claude subscription (Pro, Max, Team)"
        case .console: return "Anthropic Console (API billing)"
        case .sso: return "SSO"
        }
    }

    var flag: String { "--" + rawValue }
}

@Observable
@MainActor
final class ClaudeAccountStore {
    static let shared = ClaudeAccountStore()

    enum Status { case unknown, checking, notInstalled, loggedOut, loggedIn(ClaudeAccountInfo) }

    var status: Status = .unknown
    var loggingIn = false
    var fallbackURL: URL?
    var loginError: String?
    var lastChecked: Date?

    @ObservationIgnored private var loginProcess: Process?
    @ObservationIgnored private var loginInput: FileHandle?
    @ObservationIgnored private var output = ""
    @ObservationIgnored private var reauthWatch: Task<Void, Never>?

    var isLoggedIn: Bool {
        if case .loggedIn = status { return true }
        return false
    }

    var info: ClaudeAccountInfo? {
        if case .loggedIn(let i) = status { return i }
        return nil
    }

    private static func environment(configDir: String?? = .none) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        ClaudeProfiles.apply(configDir ?? ClaudeProfiles.shared.activeOverride, to: &env)
        for key in env.keys where key == "PULLYARD_TOKEN" || key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") { env.removeValue(forKey: key) }
        if let bin = ClaudeLauncher.claudeBinary {
            env["PATH"] = [(bin as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        }
        if let browser = LinkBrowser.helperScript() { env["BROWSER"] = browser }
        return env
    }

    func refresh(force: Bool = false) async {
        if !force, isLoggedIn, let last = lastChecked, Date().timeIntervalSince(last) < 60 { return }
        guard let bin = ClaudeLauncher.claudeBinary else {
            status = .notInstalled
            return
        }
        if let endpoint = ClaudeProfiles.shared.active.endpoint {
            lastChecked = Date()
            status = .loggedIn(ClaudeAccountInfo(email: nil, orgName: nil, subscription: nil, method: "endpoint", provider: endpoint.kind == .openRouter ? endpoint.kind.title : endpoint.host))
            return
        }
        if case .unknown = status { status = .checking }
        let env = Self.environment()
        let checkedID = ClaudeProfiles.shared.activeID
        let result = await Task.detached(priority: .userInitiated) { () -> [String: Any]? in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["auth", "status"]
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }.value
        guard checkedID == ClaudeProfiles.shared.activeID else { return }
        lastChecked = Date()
        guard let json = result else {
            status = .loggedOut
            return
        }
        if json["loggedIn"] as? Bool == true {
            if !Demo.isOn { ClaudeProfiles.shared.updateCachedInfo(email: json["email"] as? String, plan: (json["subscriptionType"] as? String)?.capitalized, org: json["orgName"] as? String) }
            status = .loggedIn(ClaudeAccountInfo(
                email: Demo.isOn ? Demo.email : json["email"] as? String,
                orgName: Demo.isOn ? nil : json["orgName"] as? String,
                subscription: (json["subscriptionType"] as? String)?.capitalized,
                method: json["authMethod"] as? String,
                provider: json["apiProvider"] as? String
            ))
        } else {
            status = .loggedOut
        }
    }

    func login(method: ClaudeLoginMethod, email: String?) {
        guard !loggingIn, let bin = ClaudeLauncher.claudeBinary else { return }
        loginError = nil
        fallbackURL = nil
        output = ""
        var args = ["auth", "login", method.flag]
        if let email, !email.trimmingCharacters(in: .whitespaces).isEmpty { args += ["--email", email.trimmingCharacters(in: .whitespaces)] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.environment = Self.environment()
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = outPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let s = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.consume(s) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.loginFinished(code: proc.terminationStatus) }
        }
        do {
            try p.run()
            loginProcess = p
            loginInput = inPipe.fileHandleForWriting
            loggingIn = true
        } catch {
            loginError = error.localizedDescription
        }
    }

    private func consume(_ s: String) {
        output += s
        if fallbackURL == nil, let range = output.range(of: "https://[^\\s]+", options: .regularExpression) {
            fallbackURL = URL(string: String(output[range]))
        }
    }

    func loginInTerminal(method: ClaudeLoginMethod, email: String?) {
        cancelLogin()
        do {
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PullYard/claude", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let scriptURL = dir.appendingPathComponent("login-\(UUID().uuidString.prefix(8)).command")
            let configExport = ClaudeProfiles.shared.activeOverride.map { "export CLAUDE_CONFIG_DIR=\(ClaudeLauncher.shellQuote($0))" } ?? ""
            var args = "auth login \(method.flag)"
            if let email = email?.trimmingCharacters(in: .whitespaces), !email.isEmpty { args += " --email \(ClaudeLauncher.shellQuote(email))" }
            let script = """
            #!/bin/bash
            export PATH="$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin:$PATH"
            unset CLAUDECODE PULLYARD_TOKEN $(env | grep -o '^CLAUDE_CODE_[A-Z_]*')
            \(configExport)
            rm -f "$0"
            clear
            if ! command -v claude >/dev/null 2>&1; then echo "claude CLI not found in PATH"; exit 1; fi
            claude \(args)
            echo
            echo "You can close this window and return to PullYard."

            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                loginError = "Terminal app not found"
                return
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([scriptURL], withApplicationAt: appURL, configuration: config)
        } catch {
            loginError = error.localizedDescription
        }
    }

    func reauthenticate(onSuccess: @escaping @MainActor () -> Void) {
        let method: ClaudeLoginMethod = (info?.method ?? "").lowercased().contains("console") ? .console : .claudeai
        status = .loggedOut
        reauthWatch?.cancel()
        loginInTerminal(method: method, email: nil)
        reauthWatch = Task { [weak self] in
            for attempt in 0..<90 {
                try? await Task.sleep(for: .seconds(min(3 + attempt, 10)))
                guard let self, !Task.isCancelled else { return }
                await self.refresh()
                if self.isLoggedIn {
                    onSuccess()
                    return
                }
            }
        }
    }

    func cancelLogin() {
        loginProcess?.terminate()
    }

    private func loginFinished(code: Int32) {
        loggingIn = false
        loginProcess = nil
        loginInput = nil
        if code != 0 && code != 15 {
            let tail = output.components(separatedBy: "\n").filter { !$0.contains("http") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(3).joined(separator: "\n")
            loginError = tail.isEmpty ? "Sign-in failed (code \(code))" : tail
        }
        Task { await refresh(force: true) }
    }

    func logout(configDir: String? = nil) async {
        let env = configDir.map { Self.environment(configDir: .some($0)) } ?? Self.environment()
        await runLogout([env])
    }

    func logout(profiles: [ClaudeProfile]) async {
        guard !profiles.isEmpty else { return }
        await runLogout(profiles.map { Self.environment(configDir: .some($0.configDir)) })
    }

    private func runLogout(_ envs: [[String: String]]) async {
        guard let bin = ClaudeLauncher.claudeBinary else { return }
        await Task.detached {
            for env in envs {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: bin)
                p.arguments = ["auth", "logout"]
                p.environment = env
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
            }
        }.value
        await refresh()
    }
}

struct ClaudeAuthView: View {
    @State private var method: ClaudeLoginMethod = .claudeai
    @State private var email = ""
    private var store: ClaudeAccountStore { ClaudeAccountStore.shared }
    static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"

    var body: some View {
        PYScrollView {
            VStack(spacing: 18) {
                Image(systemName: "terminal").font(.system(size: 34, weight: .light)).foregroundStyle(Color.syMuted)
                Text("Agents").font(.syTitle.weight(.semibold)).foregroundStyle(Color.syText)
                Text("Runs Claude Code, installed on this Mac").font(.syCallout).foregroundStyle(Color.syMuted)
                ClaudeProfileSwitcher()
                switch store.status {
                case .notInstalled: installCard
                case .unknown, .checking: PullYardLoader(size: 36)
                case .loggedOut: loginCard
                case .loggedIn(let info): ClaudeAccountCard(info: info)
                }
            }
            .padding(36)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .surface(.panel)
        .task { await store.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.refresh() }
        }
    }

    private var installCard: some View {
        card {
            Text("Claude Code isn’t installed").font(.syHeadline).foregroundStyle(Color.syText)
            Text("Install the CLI from Terminal, then press “Check again”.")
                .font(.syCallout).foregroundStyle(Color.syMuted)
            Text(Self.installCommand)
                .font(.syCallout.monospaced())
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card(radius: 8, fill: .sySunken)
            HStack {
                Button("Copy command") { copyToPasteboard(Self.installCommand) }
                Button("Docs") { openInBrowser("https://code.claude.com/docs/en/setup") }
                Spacer()
                Button("Check again") { Task { await store.refresh(force: true) } }.buttonStyle(.borderedProminent).tint(.syAgentFill)
            }
        }
    }

    private var loginCard: some View {
        card {
            Text("Sign in to Claude").font(.syHeadline).foregroundStyle(Color.syText)
            Text("Sign-in opens in your browser. The account is shared with Claude Code in Terminal.")
                .font(.syCallout).foregroundStyle(Color.syMuted)
            if store.loggingIn {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        PYLoader(size: 16)
                        Text("Confirm the sign-in in your browser…")
                    }
                    if let url = store.fallbackURL {
                        Text("Browser didn’t open, or the page shows a code? Finish the sign-in in Terminal: the code goes straight to Claude Code, never through PullYard.").font(.syCaption).foregroundStyle(Color.syMuted)
                        HStack {
                            Button("Open sign-in link") { LinkBrowser.open(url) }
                            Button("Sign in in Terminal") { store.loginInTerminal(method: method, email: email) }
                        }
                        .controlSize(.small)
                    }
                    Button("Cancel", role: .cancel) { store.cancelLogin() }
                }
            } else {
                Picker("Sign-in method", selection: $method) {
                    ForEach(ClaudeLoginMethod.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                TextField("Email (optional)", text: $email)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Sign in in Terminal") { store.loginInTerminal(method: method, email: email) }
                        .controlSize(.large)
                    Spacer()
                    Button {
                        store.login(method: method, email: email)
                    } label: {
                        Label("Sign in with browser", systemImage: "person.badge.key")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.syAgentFill)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                }
            }
            if let e = store.loginError {
                Text(e).font(.syCaption).foregroundStyle(Color.syRed).textSelection(.enabled)
            }
        }
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card(radius: 12)
    }
}

struct ClaudeAccountCard: View {
    let info: ClaudeAccountInfo
    var compact = false
    @State private var confirmLogout = false
    @State private var showAdd = false
    @State private var removeTarget: ClaudeProfile?
    @State private var editEndpoint: ClaudeProfile?
    private var store: ClaudeAccountStore { ClaudeAccountStore.shared }

    var body: some View {
        let profile = ClaudeProfiles.shared.active
        let endpoint = profile.endpoint
        HStack(spacing: 10) {
            ProfileBadge(profile: profile, size: compact ? 26 : 34)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(endpoint.map { $0.kind == .openRouter ? $0.kind.title : $0.host } ?? info.email ?? "Signed in").font(compact ? .syCallout.weight(.medium) : .syHeadline).foregroundStyle(Color.syText).lineLimit(1)
                    if ClaudeProfiles.shared.visible.count > 1 {
                        Text(profile.label).font(.syCaption2.weight(.semibold)).foregroundStyle(Color.syMuted)
                            .padding(.horizontal, 5).background(Capsule().fill(Color.syMuted.opacity(0.14)))
                    }
                }
                HStack(spacing: 5) {
                    if let endpoint {
                        Text(endpoint.model.flatMap { $0.isEmpty ? nil : $0 } ?? "Default models").lineLimit(1).truncationMode(.middle)
                        if !AgentEndpoints.hasKey(profileID: profile.id) {
                            Label("API key missing", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.syAmber)
                        }
                    }
                    if let org = info.orgName { Text(org).lineLimit(1) }
                    if let plan = info.subscription {
                        Text(plan)
                            .font(.syCaption2.weight(.semibold))
                            .foregroundStyle(Color.syMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.syMuted.opacity(0.14)))
                    } else if info.method == "console" || info.provider != "firstParty" {
                        Text(info.provider == "firstParty" ? "API" : (info.provider ?? "API")).font(.syCaption2)
                    }
                }
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
            }
            Spacer(minLength: 4)
            Menu {
                ClaudeProfileMenuItems(showAdd: $showAdd, removeTarget: $removeTarget)
                Divider()
                if endpoint != nil {
                    Button("Edit Endpoint…") { editEndpoint = profile }
                    if endpoint?.kind == .openRouter { Button("OpenRouter Activity") { openInBrowser("https://openrouter.ai/activity") } }
                } else {
                    Button("Sign Out of This Account…", role: .destructive) { confirmLogout = true }
                    Divider()
                    Button("Usage Page") { openInBrowser("https://claude.ai/settings/usage") }
                }
                Button("Refresh Status") { Task { await store.refresh(force: true) } }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More actions")
        }
        .padding(compact ? 8 : 14)
        .card(radius: 10)
        .modifier(ProfileSheets(showAdd: $showAdd, removeTarget: $removeTarget))
        .sheet(item: $editEndpoint) { AddClaudeProfileSheet(editing: $0) }
        .confirmationDialog("Sign out of Claude Code?", isPresented: $confirmLogout) {
            Button("Sign out", role: .destructive) { Task { await store.logout() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ClaudeProfiles.shared.active.isDefault ? "This also signs out Claude Code in Terminal. You can sign in again afterwards, including with another account." : "Signs out only “\(ClaudeProfiles.shared.active.label)”. Other accounts are not affected.")
        }
    }
}
