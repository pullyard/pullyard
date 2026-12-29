import StackNotesKit
import SwiftUI

@main
enum Main {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.contains(StackNotesMCP.flag) {
            StackNotesMCPServer.run(arguments: CommandLine.arguments)
        } else if CommandLine.arguments.contains("--selftest") {
            SelfTest.run()
        } else {
            LegacyMigration.run()
            DispatchQueue.global(qos: .utility).async { Updater.clearQuarantine() }
            UserDefaults.standard.register(defaults: ["pollInterval": 30.0])
            PullYardApp.main()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var workspace: ClaudeWorkspace?
    static weak var app: AppModel?
    static var flushDrafts: (() -> Void)?
    private var closeKeyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        closeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            Self.closeSessionInsteadOfWindow(event) ? nil : event
        }
    }

    /// Closing a window (⌘W or the red button) never quits; only ⌘Q / Quit does.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon with no window open brings the main window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MenuBarStatusItem.shared.openWindow?("main") }
        return true
    }

    /// ⌘W never closes the main window. It closes the agent session on screen when there is one,
    /// and otherwise does nothing. Other windows (detail, settings, shortcuts) keep the usual ⌘W.
    private static func closeSessionInsteadOfWindow(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods == .command, event.charactersIgnoringModifiers?.lowercased() == "w" else { return false }
        guard let window = event.window ?? NSApp.keyWindow,
              window.identifier?.rawValue.hasPrefix("main") == true
        else { return false }
        if window.attachedSheet == nil,
           let app, app.phase == .loggedIn, app.section == .claude,
           let ws = workspace, ws.pendingClose == nil,
           let tab = ws.selectedTab {
            ws.requestClose(tab)
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.flushDrafts?()
        guard let ws = Self.workspace else { return .terminateNow }
        ws.saveOpenTabs()
        let busy = ws.busyTabCount
        guard busy > 0, AgentDefaults.shared.confirmQuit else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = busy == 1 ? "An agent is still working" : "\(busy) agents are still working"
        alert.informativeText = "Quitting stops them mid-task. Their conversations are saved and reopen next time, but unfinished work is interrupted."
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

struct PullYardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app: AppModel

    init() {
        let app = AppModel()
        _app = State(initialValue: app)
        DispatchQueue.main.async {
            ScrollActivity.start()
            ScrollProbe.start(app: app)
            ChatFixture.start(app: app)
        }
    }

    var body: some Scene {
        Window("PullYard", id: "main") {
            ThemedRoot {
                WindowRootFrame(minWidth: 960, minHeight: 600) {
                    RootView()
                        .environment(app)
                        .onOpenURL { app.handle(url: $0) }
                        .modifier(MenuBarStatusAttach(app: app))
                }
            }
        }
        .defaultSize(width: 1380, height: 860)
        .commands {
            CommandGroup(after: .newItem) {
                OpenInNewWindowCommand(app: app)
            }
            ToolbarCommands()
            SidebarCommands()
            CommandMenu("Pull Request") {
                PullRequestCommands(app: app)
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton()
                Button("Buy Me a Pizza…") { openInBrowser(Support.pizzaURL) }
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Copy Short Link") { if let ref = app.frontItem { app.copyShortLink(ref) } }
                    .keyboardShortcut(AppCommand.copyShortLink)
                    .disabled(app.frontItem == nil)
            }
            CommandGroup(after: .toolbar) {
                Button("Refresh") { app.refresh() }
                    .keyboardShortcut(AppCommand.refresh)
                    .disabled(app.phase != .loggedIn)
                BlameCommand()
                Divider()
                TextZoomCommands()
                Divider()
            }
            CommandMenu("Go") {
                Button("Command Palette…") { app.showCommandPalette.toggle() }
                    .keyboardShortcut(AppCommand.palette)
                    .disabled(app.phase != .loggedIn)
                Button("Open by Link…") { app.showOpenLink = true }
                    .keyboardShortcut(AppCommand.openLink)
                    .disabled(app.phase != .loggedIn || app.forge != nil)
                Button("Back") { app.goBack() }
                    .keyboardShortcut(AppCommand.back)
                    .disabled(app.detailPath.isEmpty || app.section == .claude)
                Button("Forward") { app.goForward() }
                    .keyboardShortcut(AppCommand.forward)
                    .disabled(app.forwardRoutes.isEmpty || app.section == .claude)
                Divider()
                GoSectionCommands(app: app)
                Divider()
                Button("Go to Session…") { app.showQuickOpen = true }
                    .keyboardShortcut(AppCommand.goToSession)
                    .disabled(app.phase != .loggedIn)
                Button("New Agent Session") { app.newAgentSession() }
                    .keyboardShortcut(AppCommand.newSession)
                    .disabled(app.phase != .loggedIn)
                Button("Close Session") { if let tab = app.claude.selectedTab { app.claude.requestClose(tab) } }
                    .keyboardShortcut(AppCommand.closeSession)
                    .disabled(app.section != .claude || app.claude.selectedTab == nil)
                Button("Next Session") { app.claude.cycleTab(1) }
                    .keyboardShortcut(AppCommand.nextSession)
                    .disabled(app.phase != .loggedIn || app.section != .claude)
                Button("Previous Session") { app.claude.cycleTab(-1) }
                    .keyboardShortcut(AppCommand.previousSession)
                    .disabled(app.phase != .loggedIn || app.section != .claude)
                Divider()
                Button("Lock Now") { app.lockNow() }
                    .keyboardShortcut(AppCommand.lock)
                    .disabled(!app.canLock)
            }
            CommandGroup(replacing: .help) {
                HelpCommands(app: app)
            }
        }

        WindowGroup("Detail", for: Route.self) { $route in
            ThemedRoot {
                if let route {
                    WindowRootFrame(minWidth: 720, minHeight: 520) {
                        DetachedRouteWindow(route: route).environment(app)
                    }
                }
            }
        }
        .defaultSize(width: 1120, height: 820)
        .commandsRemoved()

        Window("Software Update", id: "update") {
            ThemedRoot { UpdateView() }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("Keyboard Shortcuts", id: "shortcuts") {
            ThemedRoot { ShortcutsView() }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("Diagnostics", id: "diagnostics") {
            ThemedRoot { DiagnosticsView() }
        }
        .defaultSize(width: 980, height: 640)

        Settings {
            ThemedRoot { SettingsView().environment(app) }
        }
    }
}

struct GoSectionCommands: View {
    let app: AppModel

    var body: some View {
        let forge = app.forge != nil
        Group {
        if !forge {
            Button("Overview") { app.section = .overview }.keyboardShortcut(AppCommand.overview)
        }
        Button("Review Requests") { app.section = .prs(.reviewRequested) }
            .keyboardShortcut("1")
            .disabled(forge && !app.forgeSupports(.prs(.reviewRequested)))
        Button(app.provider == .gitlab ? "My Merge Requests" : "My Pull Requests") { app.section = .prs(.mine) }
            .keyboardShortcut("2")
            .disabled(forge && !app.forgeSupports(.prs(.mine)))
        Button(forge ? (app.forgeCaps.inboxTitle ?? "Notifications") : "Notifications") { app.section = .notifications }
            .keyboardShortcut("3")
            .disabled(forge && !app.forgeSupports(.notifications))
        Button(app.provider.repositoriesTitle) { app.section = .repos }
            .keyboardShortcut("4")
            .disabled(forge && !app.forgeSupports(.repos))
        if !forge {
            Button("Projects") { app.section = .projects }.keyboardShortcut("5")
        }
        Button("Agents") { app.section = .claude }.keyboardShortcut("6")
        }
        .disabled(app.phase != .loggedIn)
    }
}

struct HelpCommands: View {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Welcome Tour") { withAnimation(Motion.smooth) { app.showOnboarding = true } }
            .disabled(app.phase != .loggedIn)
        Button("What’s New in PullYard") { WhatsNew.shared.showCurrent() }
        Button("Keyboard Shortcuts") { openWindow(id: "shortcuts") }
            .keyboardShortcut(AppCommand.shortcuts)
        Button("PullYard Website") { openInBrowser("https://pullyard.app") }
        Divider()
        Button("Report a Problem…") { FeedbackLinks.open(.problem, provider: app.provider) }
        Button("Suggest a Feature…") { FeedbackLinks.open(.feature, provider: app.provider) }
    }
}

struct ShortcutsView: View {
    var body: some View {
        PYScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(CommandGroupKind.allCases, id: \.self) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(group.rawValue).font(.syHeadline).foregroundStyle(Color.syText)
                        ForEach(AppCommand.listed(in: group)) { command in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(command.listGlyph)
                                    .font(.syCallout.monospaced())
                                    .foregroundStyle(Color.syText)
                                    .frame(width: 130, alignment: .leading)
                                Text(command.listTitle).font(.syCallout).foregroundStyle(Color.syMuted)
                                Spacer(minLength: 0)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
            .padding(20)
        }
        .frame(width: 520, height: 600)
        .glassSheetBackground()
    }
}

struct TextZoomCommands: View {
    private let zoom = TextZoom.shared

    var body: some View {
        Button("Actual Size") { zoom.reset() }
            .keyboardShortcut(AppCommand.actualSize)
            .disabled(zoom.isDefault)
        Button("Zoom In") { zoom.zoomIn() }
            .keyboardShortcut(AppCommand.zoomIn)
            .disabled(!zoom.canZoomIn)
        Button("Zoom Out") { zoom.zoomOut() }
            .keyboardShortcut(AppCommand.zoomOut)
            .disabled(!zoom.canZoomOut)
    }
}

struct BlameFocusKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    var blame: Binding<Bool>? {
        get { self[BlameFocusKey.self] }
        set { self[BlameFocusKey.self] = newValue }
    }
}

struct BlameCommand: View {
    @FocusedBinding(\.blame) private var blame

    var body: some View {
        Toggle("Blame", isOn: Binding(get: { blame ?? false }, set: { blame = $0 }))
            .keyboardShortcut(AppCommand.blame)
            .disabled(blame == nil)
    }
}
