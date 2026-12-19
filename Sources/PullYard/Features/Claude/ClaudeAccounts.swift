import AppKit
import SwiftUI

struct ClaudeProfile: Codable, Identifiable, Hashable {
    var id: String
    var label: String
    var configDir: String?
    var email: String?
    var plan: String?
    var org: String?
    var owner: String?
    var endpoint: AgentEndpoint?

    var isDefault: Bool { configDir == nil }
    var initial: String { String((label.isEmpty ? (email ?? "C") : label).prefix(1)).uppercased() }
}

@Observable
@MainActor
final class ClaudeProfiles {
    static let shared = ClaudeProfiles()
    static let defaultID = "default"
    private static let listKey = "claude.profiles"
    private static let activeKey = "claude.activeProfile"
    private static let activeByOwnerKey = "claude.activeProfileByAccount"
    private static let shared_items = ["settings.json", "CLAUDE.md", "RTK.md", "skills", "commands", "plugins", "agents", "output-styles", "keybindings.json"]

    var profiles: [ClaudeProfile]
    var activeID: String
    var scope: String?
    private var activeByOwner: [String: String]

    private init() {
        var list: [ClaudeProfile] = []
        if let data = UserDefaults.standard.data(forKey: Self.listKey), let decoded = try? JSONDecoder().decode([ClaudeProfile].self, from: data) {
            list = decoded
        }
        if !list.contains(where: { $0.id == Self.defaultID }) {
            list.insert(ClaudeProfile(id: Self.defaultID, label: "Main", configDir: nil), at: 0)
        }
        profiles = list
        let saved = UserDefaults.standard.string(forKey: Self.activeKey) ?? Self.defaultID
        activeID = list.contains { $0.id == saved } ? saved : Self.defaultID
        activeByOwner = UserDefaults.standard.dictionary(forKey: Self.activeByOwnerKey) as? [String: String] ?? [:]
    }

    var active: ClaudeProfile { profiles.first { $0.id == activeID } ?? profiles[0] }

    var visible: [ClaudeProfile] {
        guard let scope else { return profiles }
        return profiles.filter { $0.owner == scope }
    }

    func owned(by owner: String) -> [ClaudeProfile] {
        profiles.filter { $0.owner == owner }
    }

    func preferred(for owner: String) -> ClaudeProfile? {
        let mine = owned(by: owner)
        return mine.first { $0.id == activeByOwner[owner] } ?? mine.first { $0.id == activeID } ?? mine.first
    }

    func claimUnowned(for owner: String) -> Bool {
        var claimed = false
        for i in profiles.indices where profiles[i].owner == nil {
            profiles[i].owner = owner
            claimed = true
        }
        if claimed { save() }
        return claimed
    }

    func release(_ id: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].owner = nil
        profiles[i].email = nil
        profiles[i].plan = nil
        profiles[i].org = nil
        activeByOwner = activeByOwner.filter { $0.value != id }
        save()
    }

    static var baseDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PullYard/ClaudeAccounts", isDirectory: true)
    }

    static var defaultConfigDir: String {
        if let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !env.isEmpty { return env }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
    }

    func configDir(for profile: ClaudeProfile? = nil) -> String {
        (profile ?? active).configDir ?? Self.defaultConfigDir
    }

    nonisolated static func apply(_ configDir: String?, to env: inout [String: String]) {
        if let configDir {
            env["CLAUDE_CONFIG_DIR"] = configDir
        }
        if let endpoint = AgentEndpoints.environment(configDir: configDir) {
            env.merge(endpoint) { _, new in new }
        }
    }

    var activeOverride: String? { active.configDir }

    func profile(configDir: String?) -> ClaudeProfile? {
        profiles.first { $0.configDir == configDir }
    }

    func profile(id: String?) -> ClaudeProfile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }

    var hasSeveral: Bool { visible.count > 1 }

    private func save() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: Self.listKey) }
        UserDefaults.standard.set(activeID, forKey: Self.activeKey)
        UserDefaults.standard.set(activeByOwner, forKey: Self.activeByOwnerKey)
    }

    func updateCachedInfo(email: String?, plan: String?, org: String?) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        if profiles[i].email != email || profiles[i].plan != plan || profiles[i].org != org {
            profiles[i].email = email
            profiles[i].plan = plan
            profiles[i].org = org
            save()
        }
    }

    @discardableResult
    func add(label: String, shareSettings: Bool, owner: String? = nil, endpoint: AgentEndpoint? = nil, key: String? = nil) throws -> ClaudeProfile {
        let id = UUID().uuidString.lowercased()
        let dir = Self.baseDir.appendingPathComponent(id, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if shareSettings {
            let source = URL(fileURLWithPath: Self.defaultConfigDir)
            for item in Self.shared_items {
                let src = source.appendingPathComponent(item)
                guard fm.fileExists(atPath: src.path) else { continue }
                try? fm.createSymbolicLink(at: dir.appendingPathComponent(item), withDestinationURL: src)
            }
        }
        let name = label.trimmingCharacters(in: .whitespaces)
        if endpoint != nil, let key { try Keychain.save(key, account: AgentEndpoint.keychainAccount(profileID: id)) }
        let profile = ClaudeProfile(id: id, label: name.isEmpty ? "Account \(profiles.count + 1)" : name, configDir: dir.path, owner: owner ?? scope, endpoint: endpoint)
        profiles.append(profile)
        save()
        return profile
    }

    func rename(_ id: String, to label: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        let name = label.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        profiles[i].label = name
        save()
    }

    func updateEndpoint(_ id: String, endpoint: AgentEndpoint, key: String?) throws {
        guard let i = profiles.firstIndex(where: { $0.id == id }), !profiles[i].isDefault else { return }
        if let key, !key.isEmpty { try Keychain.save(key, account: AgentEndpoint.keychainAccount(profileID: id)) }
        profiles[i].endpoint = endpoint
        save()
    }

    func remove(_ id: String) {
        guard id != Self.defaultID else { return }
        Keychain.delete(account: AgentEndpoint.keychainAccount(profileID: id))
        profiles.removeAll { $0.id == id }
        activeByOwner = activeByOwner.filter { $0.value != id }
        if activeID == id { activeID = Self.defaultID }
        save()
    }

    func setActive(_ id: String) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        activeID = id
        if let owner = profile.owner { activeByOwner[owner] = id }
        save()
    }
}

@MainActor
enum AgentRename {
    static func ask(title: String, info: String, current: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func account(_ profile: ClaudeProfile) {
        let detail = profile.email.map { "Signed in as \($0). " } ?? ""
        guard let name = ask(title: "Rename account", info: detail + "The name is only shown in PullYard.", current: profile.label) else { return }
        ClaudeProfiles.shared.rename(profile.id, to: name)
    }
}

extension AppModel {
    func switchClaudeProfile(to id: String) {
        guard id != ClaudeProfiles.shared.activeID, ClaudeProfiles.shared.visible.contains(where: { $0.id == id }) else { return }
        ClaudeProfiles.shared.setActive(id)
        ClaudeUsageStore.shared.windows = []
        ClaudeUsageStore.shared.subscription = nil
        if claude.accountFilter != nil { claude.accountFilter = id }
        let next = ClaudeProfiles.shared.active
        if let endpoint = next.endpoint {
            ClaudeAccountStore.shared.status = .loggedIn(ClaudeAccountInfo(email: nil, orgName: nil, subscription: nil, method: "endpoint", provider: endpoint.kind == .openRouter ? endpoint.kind.title : endpoint.host))
        } else if let email = next.email {
            ClaudeAccountStore.shared.status = .loggedIn(ClaudeAccountInfo(email: email, orgName: next.org, subscription: next.plan, method: nil, provider: "firstParty"))
        } else {
            ClaudeAccountStore.shared.status = .checking
        }
        Task {
            await ClaudeAccountStore.shared.refresh(force: true)
            await claude.reloadProjects()
        }
    }

    func removeClaudeProfile(_ id: String) {
        let profiles = ClaudeProfiles.shared
        guard let profile = profiles.visible.first(where: { $0.id == id }), !profile.isDefault else { return }
        if profiles.activeID == id {
            if let other = profiles.visible.first(where: { $0.id != id }) {
                switchClaudeProfile(to: other.id)
            } else if let fresh = try? profiles.add(label: "Claude", shareSettings: false) {
                switchClaudeProfile(to: fresh.id)
            }
        }
        claude.closeTabs(configDir: profile.configDir)
        Task {
            await ClaudeAccountStore.shared.logout(configDir: profile.configDir)
            profiles.remove(id)
            await claude.reloadProjects()
        }
    }
}

struct ClaudeProfileMenuItems: View {
    @Environment(AppModel.self) private var app
    @Binding var showAdd: Bool
    @Binding var removeTarget: ClaudeProfile?

    var body: some View {
        let profiles = ClaudeProfiles.shared
        Section("Claude accounts") {
            ForEach(profiles.visible) { p in
                Button {
                    app.switchClaudeProfile(to: p.id)
                } label: {
                    let text = p.label + (p.email.map { " — \($0)" } ?? "")
                    if p.id == profiles.activeID { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
            }
        }
        Button("Add Account…") { showAdd = true }
        Button("Rename “\(profiles.active.label)”…") { AgentRename.account(profiles.active) }
        if !profiles.active.isDefault {
            Button("Remove “\(profiles.active.label)”…", role: .destructive) { removeTarget = profiles.active }
        }
    }
}

struct ClaudeProfileSwitcher: View {
    @Environment(AppModel.self) private var app
    @State private var showAdd = false
    @State private var removeTarget: ClaudeProfile?

    var body: some View {
        let active = ClaudeProfiles.shared.active
        Menu {
            ClaudeProfileMenuItems(showAdd: $showAdd, removeTarget: $removeTarget)
        } label: {
            HStack(spacing: 6) {
                ProfileBadge(profile: active, size: 18)
                Text(active.label).lineLimit(1)
                if ClaudeProfiles.shared.visible.count > 1 {
                    Text("\(ClaudeProfiles.shared.visible.count)").font(.syCaption2).foregroundStyle(Color.syMuted)
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Switch Claude account")
        .modifier(ProfileSheets(showAdd: $showAdd, removeTarget: $removeTarget))
    }
}

struct ProfileSheets: ViewModifier {
    @Environment(AppModel.self) private var app
    @Binding var showAdd: Bool
    @Binding var removeTarget: ClaudeProfile?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showAdd) { AddClaudeProfileSheet() }
            .confirmationDialog("Remove account?", isPresented: Binding(get: { removeTarget != nil }, set: { if !$0 { removeTarget = nil } }), presenting: removeTarget) { p in
                Button("Sign out and remove “\(p.label)”", role: .destructive) { app.removeClaudeProfile(p.id) }
                Button("Cancel", role: .cancel) {}
            } message: { p in
                Text("The app signs out of this account and removes it from the list. Its history folder stays on disk: \(p.configDir ?? "")")
            }
    }
}

struct ProfileBadge: View {
    let profile: ClaudeProfile
    var size: CGFloat = 22

    var body: some View {
        let color = profile.isDefault ? Color.syMuted : ProjectPalette.color(for: profile.id)
        ZStack {
            Circle().fill(color.opacity(0.18))
            Circle().strokeBorder(color.opacity(0.35))
            Text(profile.initial).font(.system(size: size * 0.5, weight: .medium)).foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }
}

struct AddClaudeProfileSheet: View {
    enum Access: Hashable { case signIn, endpoint(AgentEndpoint.Kind) }

    var editing: ClaudeProfile? = nil
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var share = true
    @State private var access: Access = .signIn
    @State private var baseURL = AgentEndpoint.openRouterURL
    @State private var key = ""
    @State private var model = ""
    @State private var error: String?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var ownsMain: Bool { ClaudeProfiles.shared.visible.contains { $0.isDefault } }

    private var kind: AgentEndpoint.Kind? {
        if case .endpoint(let k) = access { return k }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editing == nil ? "New Claude account" : "Edit endpoint").font(.syHeadline)
            if editing == nil {
                accessPicker
                .onChange(of: access) { _, new in
                    if new == .endpoint(.openRouter) { baseURL = AgentEndpoint.openRouterURL }
                    if new == .endpoint(.custom), baseURL == AgentEndpoint.openRouterURL { baseURL = "" }
                    error = nil
                }
                Text(kind == nil ? "The account gets its own sign-in, session history and limits. Sign-in opens right after." : "Claude Code sends requests to this endpoint with your API key. Usage is billed by the endpoint, not your Claude plan.")
                    .font(.syCallout)
                    .foregroundStyle(Color.syMuted)
                    .fixedSize(horizontal: false, vertical: true)
                TextField(kind == .openRouter ? "Name, e.g. “OpenRouter”" : "Name, e.g. “Personal” or “Work”", text: $label)
                    .glassSheetTextField()
                    .onSubmit(create)
            }
            if kind != nil {
                endpointFields
            }
            if editing == nil, ownsMain {
                Toggle("Use my settings, CLAUDE.md, skills and plugins from the main account", isOn: $share)
                    .toggleStyle(.checkbox)
            }
            if let error { Text(error).font(.syCaption).foregroundStyle(Color.syRed) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(editing != nil ? "Save" : kind == nil ? "Create and sign in" : "Create", action: create)
                    .glassSheetPrimary(tint: .syCoralFill, plainTint: .syCoralFill)
                    .keyboardShortcut(.defaultAction)
            }
            .glassSheetPills()
        }
        .padding(20)
        .frame(width: 500)
        .glassSheetBackground()
        .onAppear {
            guard let endpoint = editing?.endpoint else { return }
            access = .endpoint(endpoint.kind)
            baseURL = endpoint.baseURL
            model = endpoint.model ?? ""
        }
    }

    @ViewBuilder private var accessPicker: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            GlassSegmented(selection: $access, options: [(Access.signIn, "Claude sign-in")] + AgentEndpoint.Kind.allCases.map { (Access.endpoint($0), $0.title) }, fill: true)
                .accessibilityLabel("Access")
        } else {
            Picker("Access", selection: $access) {
                Text("Claude sign-in").tag(Access.signIn)
                ForEach(AgentEndpoint.Kind.allCases) { Text($0.title).tag(Access.endpoint($0)) }
            }
            .pickerStyle(.segmented).tint(Color.sySlateFill)
            .labelsHidden()
        }
    }

    @ViewBuilder private var endpointFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            if kind == .custom {
                TextField("Base URL, e.g. https://gateway.example.com", text: $baseURL)
                    .glassSheetTextField()
            }
            SecureField(editing != nil ? "API key (leave empty to keep the saved key)" : kind == .openRouter ? "OpenRouter API key (sk-or-…)" : "API key", text: $key)
                .glassSheetTextField()
            TextField(kind == .openRouter ? "Model (optional), e.g. anthropic/claude-sonnet-4.5" : "Model (optional)", text: $model)
                .glassSheetTextField()
            Text("The key is stored in the macOS Keychain and passed only to Claude Code for this account. Your Claude sign-in is not used here; Remote Control and plan usage limits are not available.")
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                .fixedSize(horizontal: false, vertical: true)
            if kind == .openRouter {
                Button("Get an OpenRouter key") { openInBrowser("https://openrouter.ai/settings/keys") }
                    .buttonStyle(.link)
                    .font(.syCaption)
            }
        }
    }

    private func create() {
        error = nil
        do {
            guard let kind else {
                let p = try ClaudeProfiles.shared.add(label: label, shareSettings: share && ownsMain)
                app.switchClaudeProfile(to: p.id)
                app.section = .claude
                dismiss()
                return
            }
            if let problem = AgentEndpoint.problem(baseURL: baseURL) {
                error = problem
                return
            }
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedModel = model.trimmingCharacters(in: .whitespaces)
            let endpoint = AgentEndpoint(kind: kind, baseURL: AgentEndpoint.normalized(baseURL), model: trimmedModel.isEmpty ? nil : trimmedModel)
            if let editing {
                try ClaudeProfiles.shared.updateEndpoint(editing.id, endpoint: endpoint, key: trimmedKey)
                Task { await ClaudeAccountStore.shared.refresh(force: true) }
                dismiss()
                return
            }
            guard !trimmedKey.isEmpty else {
                error = "Enter the API key."
                return
            }
            let name = label.trimmingCharacters(in: .whitespaces)
            let p = try ClaudeProfiles.shared.add(label: name.isEmpty ? kind.title : name, shareSettings: share && ownsMain, endpoint: endpoint, key: trimmedKey)
            app.switchClaudeProfile(to: p.id)
            app.section = .claude
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

enum ClaudeTrust {
    static func stateFile(configDir: String?) -> URL {
        if let configDir { return URL(fileURLWithPath: configDir).appendingPathComponent(".claude.json") }
        if let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env).appendingPathComponent(".claude.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    static func isTrusted(_ folder: String, in json: [String: Any]) -> Bool {
        guard let projects = json["projects"] as? [String: Any] else { return false }
        var path = (folder as NSString).standardizingPath
        while true {
            if let entry = projects[path] as? [String: Any], entry["hasTrustDialogAccepted"] as? Bool == true { return true }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path || parent.isEmpty { return false }
            path = parent
        }
    }

    static func mirror(folder: String, configDir: String?) {
        guard let configDir else { return }
        let target = stateFile(configDir: configDir)
        let source = stateFile(configDir: nil)
        guard target.path != source.path,
              let mainData = try? Data(contentsOf: source),
              let main = try? JSONSerialization.jsonObject(with: mainData) as? [String: Any],
              isTrusted(folder, in: main),
              let data = try? Data(contentsOf: target),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !isTrusted(folder, in: json) else { return }
        var projects = json["projects"] as? [String: Any] ?? [:]
        let key = (folder as NSString).standardizingPath
        var entry = projects[key] as? [String: Any] ?? [:]
        entry["hasTrustDialogAccepted"] = true
        projects[key] = entry
        json["projects"] = projects
        guard let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]) else { return }
        try? out.write(to: target, options: .atomic)
    }
}
