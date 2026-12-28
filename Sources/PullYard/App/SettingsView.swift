import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage(SplitAppShell.flagKey) private var nativeSplit = false
    @AppStorage("pollInterval") private var pollInterval = 30.0
    @AppStorage("oauthClientID") private var clientID = ""
    @AppStorage(Theme.styleKey) private var themeStyle = ThemeStyle.pullyard.rawValue
    @AppStorage(Theme.appearanceKey) private var appearance = AppearanceMode.auto.rawValue
    @AppStorage(Theme.colorModeKey) private var colorMode = ColorMode.graphite.rawValue
    @AppStorage(Theme.glassKey) private var glass = GlassLevel.off.rawValue
    @State private var browserTick = 0
    @State private var confirmClaudeLogout = false
    @State private var loggingOut = false
    @State private var showAddProfile = false
    @State private var showAddAccount = false
    @State private var pendingSwitch: GitAccount?
    @State private var confirmSignOut = false
    @State private var showLicenses = false
    @State private var tokenStatus: String?
    @State private var tokenFailed = false
    @State private var refreshingToken = false
    @State private var link = PYLinkServer.shared
    @State private var revealClicks = PYLinkRevealClicks()
    @AppStorage("clipboard.watch") private var watchClipboard = true
    @AppStorage(ListDensity.key) private var density: ListDensity = ListDensity.defaultValue
    @AppStorage("settings.tab") private var tab = "general"
    @AppStorage(SessionCost.budgetKey) private var sessionBudget = 0.0
    @AppStorage(Updater.autoCheckKey) private var autoCheckUpdates = true
    @AppStorage(Updater.devChannelKey) private var devUpdates = false
    @AppStorage(Diagnostics.enabledKey) private var diagnosticsEnabled = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Glass on: the window draws the theme backdrop and the sections float on it as glass.
    private var glassOn: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabBar(selection: $tab)
            Group {
                switch tab {
                case "accounts": accountsForm
                case "agents": AgentSettingsForm()
                case "integrations": integrationsForm
                case SettingsTab.iphone where link.revealed: PYLinkSettingsView()
                case "advanced": advancedForm
                default: generalForm
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(glassOn ? Color.clear : Theme.isBrand ? Color.syPanel : Color.clear)
        .background {
            // Same static mesh as the main window (no frame reporting: that belongs to the main window).
            if glassOn { ThemeBackdrop().ignoresSafeArea().allowsHitTesting(false) }
        }
        .background(SettingsWindowChrome())
        .tint(Color.syAccentFill)
        .task { await ClaudeAccountStore.shared.refresh() }
        .sheet(isPresented: $showAddProfile) { AddClaudeProfileSheet().environment(app) }
        .sheet(isPresented: $showLicenses) { LicensesSheet() }
        .modifier(AccountDialogs(pendingSwitch: $pendingSwitch, confirmSignOut: $confirmSignOut, showAdd: $showAddAccount))
        .confirmationDialog("Sign out of Claude Code?", isPresented: $confirmClaudeLogout) {
            Button("Sign out", role: .destructive) {
                loggingOut = true
                Task {
                    app.claude.sleepAll()
                    await ClaudeAccountStore.shared.logout()
                    loggingOut = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This also signs out Claude Code in Terminal. Open sessions will go to sleep. You can sign in again (including with another account) here or in the Agents section.")
        }
        .frame(width: glassOn ? 600 : 560, height: 580)
    }

    private var generalForm: some View {
        Form {
            Section {
                SettingsSegmented(title: "Theme", selection: $themeStyle,
                                  options: ThemeStyle.allCases.map { ($0.rawValue, $0.title) })
                SettingsSegmented(title: "Mode", selection: $appearance,
                                  options: AppearanceMode.allCases.map { ($0.rawValue, $0.title) })
                if themeStyle == ThemeStyle.pullyard.rawValue {
                    LabeledContent("Colour") {
                        ColorModePicker(selection: $colorMode)
                    }
                    Text((ColorMode(rawValue: colorMode) ?? .graphite).detail)
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                }
                CustomColourRows()
                if GlassSupport.isAvailable {
                    SettingsSegmented(title: "Glass", selection: $glass,
                                      options: GlassLevel.allCases.map { ($0.rawValue, $0.title) })
                    .help("Liquid Glass for sidebars, bars and the chat composer. Off keeps solid surfaces.")
                }
                Picker("Text size", selection: Binding(get: { Double(TextZoom.shared.scale) }, set: { TextZoom.shared.setScale(CGFloat($0)) })) {
                    ForEach(TextZoom.levels, id: \.self) { level in
                        Text(abs(level - 1) < 0.001 ? "100% (default)" : "\(Int((level * 100).rounded()))%").tag(Double(level))
                    }
                }
                .fixedSize()
                .help("Also ⌘+ and ⌘− in the main window")
                SettingsSegmented(title: "List density", selection: $density,
                                  options: ListDensity.allCases.map { ($0, $0.title) })
                .help("How much each pull request row shows")
                Toggle("Show PullYard in the menu bar", isOn: Binding(get: { app.showMenuBar }, set: { app.showMenuBar = $0 }))
            } header: {
                SettingsHeader(title: "Appearance", icon: "paintpalette.fill", color: .syViolet)
            }
            Section {
                LaunchAtLoginToggle()
            } header: {
                SettingsHeader(title: "Startup", icon: "power", color: .sySlate)
            }
            Section {
                Picker("Open links in", selection: Binding(get: { LinkBrowser.selected }, set: { LinkBrowser.selected = $0; browserTick += 1 })) {
                    Text("System default").tag(LinkBrowser.systemDefault)
                    ForEach(LinkBrowser.installed) { Text($0.name).tag($0.id) }
                }
                .id(browserTick)
                Toggle("Offer to open a copied pull request or issue link", isOn: $watchClipboard)
                    .onChange(of: watchClipboard) { app.checkClipboard() }
            } header: {
                SettingsHeader(title: "Links", icon: "link", color: .syIndigo)
            }
            Section {
                Picker("Auto-refresh lists", selection: $pollInterval) {
                    Text("Every 15 seconds").tag(15.0)
                    Text("Every 30 seconds").tag(30.0)
                    Text("Every minute").tag(60.0)
                    Text("Every 2 minutes").tag(120.0)
                    Text("Every 5 minutes").tag(300.0)
                    Text("Every 15 minutes").tag(900.0)
                }
                .onChange(of: pollInterval) { app.startPolling() }
            } header: {
                SettingsHeader(title: "Refresh", icon: "arrow.clockwise", color: .syGreen)
            }
            NotificationSettingsSection()
            DictationSettingsSection()
            Section {
                Toggle("Check for updates automatically", isOn: $autoCheckUpdates)
                Toggle(isOn: $devUpdates) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Dev updates")
                        Text("For developers: every push to the dev branch is built on GitHub, downloaded in the background and announced with a notification. Dev builds can be unstable.")
                            .font(.syCaption)
                            .foregroundStyle(Color.syMuted)
                    }
                }
                .onChange(of: devUpdates) { _, _ in
                    Task { await Updater.shared.check(userInitiated: false) }
                }
                HStack {
                    Text("Current version \(Updater.shared.currentDisplayVersion)")
                        .foregroundStyle(Color.syMuted)
                    Spacer()
                    Button("Check now") {
                        openWindow(id: "update")
                        Task { await Updater.shared.check(userInitiated: true) }
                    }
                    .disabled(Updater.shared.isBusy)
                }
                HStack {
                    Text("Preview with sample notes")
                        .foregroundStyle(Color.syMuted)
                    Spacer()
                    Button("What’s New") {
                        NSApp.keyWindow?.performClose(nil)
                        WhatsNew.shared.showPreview()
                    }
                    Button("Update available") {
                        UpdatePreview.shared.start()
                        openWindow(id: "update")
                    }
                    .disabled(Updater.shared.isBusy)
                }
            } header: {
                SettingsHeader(title: "Updates", icon: "arrow.down.circle", color: .syGreen)
            }
        }
        .settingsFormStyle()
        .surface(.panel)
    }

    private var accountsForm: some View {
        Form {
            Section {
                if let u = app.user {
                    HStack(spacing: 10) {
                        Avatar(url: u.avatarUrl, size: 36)
                        VStack(alignment: .leading) {
                            Text(u.name ?? u.login).font(.syHeadline).foregroundStyle(Color.syText)
                            Text(app.accountSubtitle ?? "").foregroundStyle(Color.syMuted)
                        }
                        Spacer()
                        Text(app.provider.title).font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                    }
                    if let account = app.account {
                        AccountLockSettings(account: account).environment(app)
                    }
                    if app.provider.isGitHub {
                        LabeledContent("Token scopes", value: app.scopes.isEmpty ? "fine-grained / unknown" : app.scopes.joined(separator: ", "))
                    }
                    HStack {
                        Menu("Switch Account") {
                            AccountMenuItems(pendingSwitch: $pendingSwitch, confirmSignOut: $confirmSignOut, showAdd: $showAddAccount)
                        }
                        .fixedSize()
                        if app.provider.isGitHub, GHCLI.binary != nil {
                            Button(refreshingToken ? "Refreshing…" : "Refresh token from gh") {
                                refreshingToken = true
                                tokenStatus = nil
                                Task {
                                    let failure = await app.refreshTokenFromGH()
                                    refreshingToken = false
                                    tokenFailed = failure != nil
                                    tokenStatus = failure.map { "Couldn’t read the token from gh: \($0)" } ?? "Token refreshed from gh."
                                }
                            }
                            .disabled(refreshingToken)
                        }
                        Spacer()
                        if app.canLock {
                            Button("Lock now") { app.lockNow() }
                        }
                        Button("Sign out…", role: .destructive) { confirmSignOut = true }
                    }
                    if let tokenStatus {
                        Label(tokenStatus, systemImage: tokenFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.syCaption)
                            .foregroundStyle(tokenFailed ? Color.syRed : Color.syMuted)
                    }
                } else {
                    Text("Not signed in").foregroundStyle(Color.syMuted)
                }
            } header: {
                SettingsHeader(title: "Account", icon: "person.fill", color: .syTeal)
            }
            if app.phase == .loggedIn {
                Section {
                    HStack {
                        Picker("Account", selection: Binding(get: { ClaudeProfiles.shared.activeID }, set: { app.switchClaudeProfile(to: $0) })) {
                            ForEach(ClaudeProfiles.shared.visible) { p in
                                Text(p.label + (p.email.map { " — \($0)" } ?? "")).tag(p.id)
                            }
                        }
                        Button("Add…") { showAddProfile = true }
                    }
                    switch ClaudeAccountStore.shared.status {
                    case .loggedIn(let info):
                        ClaudeAccountCard(info: info, compact: true)
                        HStack {
                            Button("Sign out of Claude Code", role: .destructive) { confirmClaudeLogout = true }
                            Spacer()
                            if loggingOut { PYLoader(size: 16) }
                        }
                        .disabled(loggingOut)
                    case .notInstalled:
                        Text("Claude Code isn’t installed").foregroundStyle(Color.syMuted)
                    default:
                        HStack {
                            Text("Not signed in to Claude").foregroundStyle(Color.syMuted)
                            Spacer()
                            Button("Sign in…") {
                                app.section = .claude
                                NSApp.activate(ignoringOtherApps: true)
                            }
                        }
                    }
                    Text("Model, permission mode and sleep settings are in the Agents tab.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                    Picker("Pause a session at", selection: $sessionBudget) {
                        ForEach(SessionCost.choices, id: \.self) { v in
                            Text(v == 0 ? "No limit" : SessionCost.format(v)).tag(v)
                        }
                    }
                    Text("When an agent session’s reported cost reaches the limit, new messages wait until you continue. Useful with API keys, OpenRouter or another endpoint; with a Claude plan the cost is an estimate.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                } header: {
                    SettingsHeader(title: "Agents", icon: "terminal.fill", color: .syCoral)
                }
            }
        }
        .settingsFormStyle()
        .surface(.panel)
    }

    private var integrationsForm: some View {
        Form {
            Section {
                JiraConnectForm()
            } header: {
                SettingsHeader(title: "Jira in PullYard — board, pull requests", icon: "ticket", color: .sySky)
            }
            Section {
                AtlassianMCPSection()
            } header: {
                SettingsHeader(title: "Atlassian MCP — for agents", icon: "point.3.connected.trianglepath.dotted", color: .syCoral)
            }
            Section {
                JiraAttachmentCacheSection()
            } header: {
                SettingsHeader(title: "Jira attachments", icon: "paperclip", color: .syViolet)
            }
        }
        .settingsFormStyle()
        .surface(.panel)
    }

    private var advancedForm: some View {
        Form {
            Section {
                Toggle("Record network diagnostics", isOn: $diagnosticsEnabled)
                    .onChange(of: diagnosticsEnabled) { Diagnostics.shared.setEnabled(diagnosticsEnabled) }
                HStack {
                    Text("Keeps the last 1000 API requests in memory: timing, size, status and rate limit. No tokens or request bodies.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                    Spacer()
                    Button("Open diagnostics") { openWindow(id: "diagnostics") }
                }
            } header: {
                SettingsHeader(title: "Diagnostics", icon: "gauge.with.dots.needle.33percent", color: .sySky)
            }
            Section {
                Toggle("Native split view", isOn: $nativeSplit)
                Text("Uses the macOS split view for the sidebar, list and detail. On macOS 26 the sidebar becomes glass. The narrow icon rail is not available in this mode. Experimental.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            } header: {
                SettingsHeader(title: "Window layout", icon: "sidebar.left", color: .syViolet)
            }
            Section {
                if glassOn {
                    LabeledContent("Client ID") {
                        TextField("Client ID", text: $clientID, prompt: Text("Client ID"))
                            .labelsHidden()
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .glassCardStyle(radius: 8)
                    }
                } else {
                    TextField("Client ID", text: $clientID)
                }
            } header: {
                SettingsHeader(title: "GitHub OAuth app (advanced)", icon: "key.fill", color: .syAmber)
            }
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Buy me a pizza").foregroundStyle(Color.syText)
                        Text("Pay what you want, from $3. PullYard stays free and open source.")
                            .font(.syCaption)
                            .foregroundStyle(Color.syMuted)
                    }
                    Spacer()
                    Button("Support…") { openInBrowser(Support.pizzaURL) }
                }
            } header: {
                SettingsHeader(title: "Support PullYard", icon: "heart.fill", color: .syCoral)
            }
            Section {
                HStack(spacing: 14) {
                    DrawnLogoMark(key: "settings-about", size: 56, colored: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PullYard")
                            .font(.sy(size: 22, weight: .semibold))
                            .foregroundStyle(Color.syText)
                        Text("Version \(Updater.shared.currentVersion)")
                            .font(.syCaption.monospacedDigit())
                            .foregroundStyle(Color.syMuted)
                            .contentShape(Rectangle())
                            .onTapGesture { if revealClicks.click() { link.reveal() } }
                            .contextMenu {
                                Button("Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("Version \(Updater.shared.currentVersion)", forType: .string)
                                }
                            }
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                Text(Legal.disclaimer)
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                HStack {
                    Text("PullYard is open source under the MIT License.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                    Spacer()
                    Button("Third-party licenses…") { showLicenses = true }
                }
            } header: {
                SettingsHeader(title: "About", icon: "info.circle.fill", color: .syMuted)
            }
        }
        .settingsFormStyle()
        .surface(.panel)
    }
}

struct AgentSettingsForm: View {
    @State private var confirmReset = false
    private var defaults: AgentDefaults { AgentDefaults.shared }

    var body: some View {
        @Bindable var d = AgentDefaults.shared
        Form {
            Section {
                SettingsSegmented(title: "Open new sessions as", selection: $d.kind,
                                  options: [(ClaudeTabKind.chat, "Chat"), (ClaudeTabKind.terminal, "Terminal")])
                Picker("Model", selection: $d.model) {
                    Text("Default").tag("")
                    ForEach(d.modelChoices) { m in
                        Text(m.description.isEmpty ? m.displayName : "\(m.displayName) — \(m.description)").tag(m.value)
                    }
                }
                Picker("Effort", selection: $d.effort) {
                    ForEach(ClaudeEffort.allCases) { Text($0.title).tag($0) }
                }
                Picker("Permission mode", selection: $d.mode) {
                    ForEach(ClaudeMode.allCases) { Text($0.title).tag($0) }
                }
                Text(d.mode.detail)
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                if d.knownModels.isEmpty {
                    Text("Open a chat once to load the full model list from Claude Code.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                }
            } header: {
                SettingsHeader(title: "New sessions", icon: "sparkles", color: .syViolet)
            } footer: {
                Text("Used for every new chat and terminal session. You can still change them per chat from the composer.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            }
            Section {
                Toggle("Remember changes made in the chat composer", isOn: $d.rememberComposerChoice)
                Text("When on, picking a model, effort or mode in a chat also makes it the default for the next chats.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            } header: {
                SettingsHeader(title: "Composer", icon: "text.cursor", color: .syIndigo)
            }
            Section {
                SettingsSegmented(title: "Send now", selection: $d.sendNowMode,
                                  options: SendNowMode.allCases.map { ($0, $0.title) })
                Text(d.sendNowMode.detail)
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            } header: {
                SettingsHeader(title: "Send now settings", icon: "bolt.fill", color: .syAmber)
            } footer: {
                Text("Applies to the Send now button on a queued message and to Auto send now in the composer.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            }
            Section {
                Picker("Sleep idle sessions after", selection: $d.idleMinutes) {
                    Text("Never").tag(0)
                    Text("5 minutes").tag(5)
                    Text("15 minutes").tag(15)
                    Text("30 minutes").tag(30)
                    Text("1 hour").tag(60)
                }
                Text("A sleeping session uses no memory. The conversation stays, and the next message picks up where it left off.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                Toggle("Reopen sessions from last time", isOn: $d.restoreTabs)
                Toggle("Warn before quitting while agents are working", isOn: $d.confirmQuit)
                TitleWaveToggle()
                Toggle("Keep agents running when the Mac is locked or the lid is closed", isOn: $d.keepAwake)
                Text(keepAwakeNote)
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            } header: {
                SettingsHeader(title: "Running sessions", icon: "moon.zzz.fill", color: .syTeal)
            }
            Section {
                ForEach(PromptLibrary.shared.prompts) { prompt in
                    SavedPromptRow(prompt: prompt)
                }
                if PromptLibrary.shared.prompts.isEmpty {
                    Text("Save a prompt from the bookmark menu in the chat composer, or add one here.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                }
                Button("Add prompt") { PromptLibrary.shared.add(text: "Describe what the agent should do", title: "New prompt") }
            } header: {
                SettingsHeader(title: "Saved prompts", icon: "bookmark.fill", color: .syCoral)
            }
            Section {
                usageRow("Today", days: 1)
                usageRow("Last 7 days", days: 7)
                usageRow("Last 30 days", days: 30)
                HStack {
                    Text("API-equivalent cost reported by Claude Code for chats run in PullYard on this Mac. With a subscription this is not what you are billed.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                    Spacer()
                    Button("Clear") { AgentUsageLedger.shared.clear() }
                        .disabled(AgentUsageLedger.shared.days.isEmpty)
                }
            } header: {
                SettingsHeader(title: "Usage", icon: "chart.bar.fill", color: .syAmber)
            }
            Section {
                HStack {
                    Text("Restore the default model, effort, mode and sleep settings.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                    Spacer()
                    Button("Reset…") { confirmReset = true }
                }
            }
        }
        .settingsFormStyle()
        .surface(.panel)
        .confirmationDialog("Reset agent settings?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { defaults.reset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Open sessions keep their current settings.")
        }
    }

    private var keepAwakeNote: String {
        let awake = AgentKeepAwake.shared
        let base = "While an agent works or waits for you, the Mac stays awake. The screen can still lock and turn off. With the lid closed, macOS keeps running only on the power adapter."
        guard AgentDefaults.shared.keepAwake else { return base }
        if awake.holding {
            let count = awake.busyCount == 1 ? "1 agent" : "\(awake.busyCount) agents"
            return "Keeping the Mac awake for \(count) now." + (awake.onBattery ? " On battery: plug in before closing the lid." : "")
        }
        return base
    }

    private func usageRow(_ title: String, days: Int) -> some View {
        let total = AgentUsageLedger.shared.total(lastDays: days)
        return LabeledContent(title) {
            Text(total.turns == 0 ? "—" : String(format: "$%.2f · %d turn%@", total.cost, total.turns, total.turns == 1 ? "" : "s"))
                .monospacedDigit()
                .foregroundStyle(Color.syMuted)
        }
    }
}

struct SettingsHeader: View {
    let title: String
    let icon: String
    let color: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        HStack(spacing: 6) {
            IconTile(systemImage: icon, color: color, size: 16)
            Text(title)
                .font(glass ? .system(size: 12, weight: .semibold) : .syBody.weight(.semibold))
                .foregroundStyle(glass ? Color.syMuted : Color.syText)
        }
    }
}

enum Legal {
    static let disclaimer = "PullYard is an independent project and is not affiliated with or endorsed by GitHub, Inc., Anthropic, PBC or Atlassian. GitHub, Claude, Claude Code and Jira are trademarks of their respective owners."
    static let noticesURL = "https://github.com/pullyard/pullyard/blob/main/Resources/THIRD-PARTY-NOTICES.txt"

    static var notices: String? {
        guard let url = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

struct LicensesSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Third-Party Licenses").font(.syHeadline).foregroundStyle(Color.syText)
            PYScrollView {
                Text(Legal.notices ?? "Licenses are bundled with the app. See \(Legal.noticesURL)")
                    .font(.syCaption.monospaced())
                    .foregroundStyle(Color.syText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .glassCardOr(radius: 8, fill: .sySunken)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                    .glassOnly { $0.buttonStyle(GlassPrimaryButtonStyle()) }
            }
        }
        .padding(20)
        .frame(width: 560, height: 480)
        .glassSheetBackground()
    }
}

struct SavedPromptRow: View {
    let prompt: SavedPrompt
    @State private var title = ""
    @State private var text = ""
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            TextField("Title", text: $title)
                .onSubmit(save)
            TextEditor(text: $text)
                .font(.syBody)
                .frame(minHeight: 70, maxHeight: 160)
                .scrollContentBackground(.hidden)
            HStack {
                Button("Delete", role: .destructive) { PromptLibrary.shared.remove(prompt.id) }
                Spacer()
                Button("Save", action: save)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (title == prompt.title && text == prompt.text))
            }
        } label: {
            Text(prompt.title).lineLimit(1)
        }
        .onAppear {
            title = prompt.title
            text = prompt.text
        }
    }

    private func save() {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        PromptLibrary.shared.update(SavedPrompt(id: prompt.id, title: name.isEmpty ? PromptLibrary.title(for: body) : name, text: body))
    }
}

enum SettingsTab {
    static let iphone = "iphone"

    static func visible(iphone revealed: Bool) -> [(id: String, title: String, icon: String)] {
        revealed ? all : all.filter { $0.id != iphone }
    }

    static let all: [(id: String, title: String, icon: String)] = [
        ("general", "General", "gearshape"),
        ("accounts", "Accounts", "person.crop.circle"),
        ("agents", "Agents", "terminal"),
        ("integrations", "Integrations", "puzzlepiece.extension"),
        (iphone, "iPhone", "iphone"),
        ("advanced", "Advanced", "wrench.and.screwdriver")
    ]
}

struct SettingsTabBar: View {
    @Binding var selection: String
    @State private var hovered: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var ns
    private var tabs: [(id: String, title: String, icon: String)] { SettingsTab.visible(iphone: PYLinkServer.shared.revealed) }

    private func isSelected(_ id: String) -> Bool {
        selection == id || (id == "general" && !tabs.contains { $0.id == selection })
    }

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            glassBar
        } else {
            plainBar
        }
    }

    /// Glass: capsule tabs (icon + title) in a pill track, the selected one with the app-wide
    /// capsule selection, like `GlassSegmented`.
    private var glassBar: some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.id) { tab in
                let selected = isSelected(tab.id)
                Button {
                    selection = tab.id
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 11.5, weight: .medium))
                        Text(tab.title)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? Color.syText : Color.syMuted)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background {
                        if selected {
                            GlassSelection(shape: Capsule())
                                .matchedGeometryEffect(id: "settings.tab", in: ns)
                        } else if hovered == tab.id {
                            Capsule().fill(GlassChrome.hoverFill(dark: scheme == .dark))
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onScrollSafeHover { h in hovered = h ? tab.id : (hovered == tab.id ? nil : hovered) }
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .glassPillStyle()
        .animation(.easeOut(duration: 0.18), value: selection)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    private var plainBar: some View {
        HStack(spacing: 2) {
            ForEach(tabs, id: \.id) { tab in
                let selected = isSelected(tab.id)
                Button {
                    selection = tab.id
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 17, weight: .regular))
                            .frame(height: 22)
                        Text(tab.title)
                            .font(.syCaption.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? Color.syAccent : Color.syMuted)
                    .frame(width: 80)
                    .padding(.vertical, 7)
                    .background {
                        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.syText.opacity(selected ? 0.08 : hovered == tab.id ? 0.04 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .onScrollSafeHover { h in hovered = h ? tab.id : (hovered == tab.id ? nil : hovered) }
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.syLine).frame(height: 1) }
    }
}

struct SettingsWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> ChromeView { ChromeView() }
    func updateNSView(_ view: ChromeView, context: Context) { view.apply() }

    final class ChromeView: NSView {
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didUpdateNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                })
            }
            apply()
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        func apply() {
            guard let window else { return }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
            if window.toolbar != nil { window.toolbar = nil }
            if Theme.isBrand, window.backgroundColor != .syWindow { window.backgroundColor = .syWindow }
        }
    }
}

// MARK: - Glass settings (glass on only; glass off keeps the native grouped Form)

/// A segmented choice row: `GlassSegmented` under glass, the native segmented picker otherwise.
struct SettingsSegmented<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]

    var body: some View {
        if GlassSegmented<Value>.isActive {
            LabeledContent(title) { GlassSegmented(selection: $selection, options: options) }
        } else {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
            }
            .pickerStyle(.segmented).tint(Color.sySlateFill)
        }
    }
}

extension View {
    /// A primary action in Settings: `GlassPrimaryButtonStyle` under glass; with glass off
    /// bordered prominent (`plainProminent`) or the button's existing style.
    func settingsPrimaryButton(tint: Color = .syAccentFill, plainProminent: Bool = true) -> some View {
        modifier(SettingsPrimaryButtonModifier(tint: tint, plainProminent: plainProminent))
    }

    /// Grouped Form with glass off; under glass, sections become glass panels on the backdrop.
    func settingsFormStyle() -> some View { modifier(SettingsFormStyleModifier()) }
}

private struct SettingsPrimaryButtonModifier: ViewModifier {
    var tint: Color
    var plainProminent: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.buttonStyle(GlassPrimaryButtonStyle(tint: tint))
        } else if plainProminent {
            content.buttonStyle(.borderedProminent)
        } else {
            content
        }
    }
}

private struct SettingsFormStyleModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *), GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content
                .formStyle(GlassSettingsFormStyle())
                .toggleStyle(SettingsSwitchRowStyle())
                .labeledContentStyle(SettingsRowLabeledStyle())
                .buttonStyle(SettingsPillButtonStyle())
                // Panels sit in a scroll view: use the pre-blended glass, no per-frame geometry.
                .environment(\.glassOverScroll, true)
        } else {
            content.formStyle(.grouped)
        }
    }
}

/// `GlassPillButtonStyle` look for Settings rows that keeps destructive buttons red.
private struct SettingsPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let destructive = configuration.role == .destructive
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(enabled ? (destructive ? Color.syRed : Color.syText) : Color.syDim)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .glassPillStyle()
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// Each Form section as a flattened glass panel (radius 16) with the header above it.
@available(macOS 15.0, *)
private struct GlassSettingsFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(sections: configuration.content) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        if !section.header.isEmpty {
                            section.header.padding(.leading, 6)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(subviews: section.content) { row in
                                row
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                if row.id != section.content.last?.id {
                                    Rectangle().fill(Color.syText.opacity(0.08)).frame(height: 0.5).padding(.leading, 14)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                        .background { LightGlass(shape: RoundedRectangle(cornerRadius: 16, style: .continuous)) }
                        if !section.footer.isEmpty {
                            section.footer
                                .font(.syCaption)
                                .foregroundStyle(Color.syMuted)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 6)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
        }
        .scrollContentBackground(.hidden)
    }
}

/// Form-style toggle row outside the system Form: label leading, native switch trailing.
private struct SettingsSwitchRowStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            configuration.label
            Spacer(minLength: 0)
            Toggle("", isOn: configuration.$isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

private struct SettingsRowLabeledStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 0)
            configuration.content.foregroundStyle(Color.syMuted)
        }
    }
}

/// Settings › Agents: turns the wave that sweeps across a working session's title on or off.
private struct TitleWaveToggle: View {
    @AppStorage(WorkingWave.enabledKey) private var enabled = true

    var body: some View {
        Toggle("Animate the titles of working sessions", isOn: $enabled)
            .help("A soft wave runs through the title of a session while its agent works")
    }
}

/// Settings › Appearance › Custom colours: the user's own backdrop (three colours, blended into
/// the window backdrop and showing through the glass) and accent. Works on top of any theme.
private struct CustomColourRows: View {
    @AppStorage(Theme.customEnabledKey) private var enabled = false
    @AppStorage(Theme.customBackdropKey) private var backdrop = ""
    @AppStorage(Theme.customAccentKey) private var accent = ""
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Toggle("Custom colours", isOn: Binding(get: { enabled }, set: { on in
            if on, backdrop.isEmpty { seedFromTheme() }
            enabled = on
        }))
        .help("Pick your own backdrop and accent colours; glass, cards and selection follow them")
        if enabled {
            LabeledContent("Backdrop") {
                HStack(spacing: 10) {
                    ForEach(0..<3, id: \.self) { i in
                        GlassColorWell(hex: backdropHex(i), help: ["Top left", "Top right", "Bottom"][i])
                    }
                }
            }
            LabeledContent("Accent") {
                GlassColorWell(hex: accentHex, help: "Accent")
            }
            HStack {
                Text("Dark mode uses deeper shades of these colours, light mode lighter ones.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                Spacer()
                Button("Reset") { seedFromTheme(); accent = "" }
            }
        }
    }

    private var colours: [UInt32] {
        backdrop.split(separator: ",").compactMap { UInt32($0, radix: 16) }
    }

    private func backdropHex(_ i: Int) -> Binding<UInt32> {
        Binding(
            get: { let c = colours; return c.count == 3 ? c[i] : 0x808080 },
            set: { new in
                var c = colours
                guard c.count == 3 else { return }
                c[i] = new
                backdrop = c.map { String(format: "%06X", $0) }.joined(separator: ",")
            }
        )
    }

    private var accentHex: Binding<UInt32> {
        Binding(
            get: { UInt32(accent, radix: 16) ?? Self.hex(Color.syAccent) },
            set: { accent = String(format: "%06X", $0) }
        )
    }

    /// Starts from the current theme's backdrop corners (dark grid, lifted back to full colour).
    private func seedFromTheme() {
        let was = Theme.customEnabled
        Theme.customEnabled = false
        let g = ThemeBackdrop.grid(dark: true)
        Theme.customEnabled = was
        let picks = [g[0], g[4], g[22]].map { h -> UInt32 in
            let r = min(255, Double(h >> 16 & 255) / 0.55), gr = min(255, Double(h >> 8 & 255) / 0.55), b = min(255, Double(h & 255) / 0.55)
            return UInt32(r) << 16 | UInt32(gr) << 8 | UInt32(b)
        }
        backdrop = picks.map { String(format: "%06X", $0) }.joined(separator: ",")
    }

    private static func hex(_ color: Color) -> UInt32 {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .gray
        return UInt32(ns.redComponent * 255) << 16 | UInt32(ns.greenComponent * 255) << 8 | UInt32(ns.blueComponent * 255)
    }
}
