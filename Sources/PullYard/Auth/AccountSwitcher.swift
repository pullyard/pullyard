import SwiftUI

struct AccountMenuItems: View {
    @Environment(AppModel.self) private var app
    @Binding var pendingSwitch: GitAccount?
    @Binding var confirmSignOut: Bool
    @Binding var showAdd: Bool

    var body: some View {
        Section("Accounts") {
            ForEach(GitAccounts.shared.accounts) { a in
                Button {
                    guard a.id != app.account?.id else { return }
                    if app.claude.tabs.contains(where: \.running) {
                        pendingSwitch = a
                    } else {
                        app.requestSwitch(to: a.id)
                    }
                } label: {
                    let text = "\(a.provider.title) — \(a.subtitle)"
                    if a.id == app.account?.id { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
            }
        }
        Button("Add Account…") { showAdd = true }
        Divider()
        Button("Sign Out…", role: .destructive) { confirmSignOut = true }
    }
}

struct AccountDialogs: ViewModifier {
    @Environment(AppModel.self) private var app
    @Binding var pendingSwitch: GitAccount?
    @Binding var confirmSignOut: Bool
    @Binding var showAdd: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showAdd) { AddAccountSheet().environment(app) }
            .confirmationDialog(
                pendingSwitch.map { "Switch to \($0.subtitle)?" } ?? "",
                isPresented: Binding(get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } }),
                presenting: pendingSwitch
            ) { a in
                Button("Switch") { app.requestSwitch(to: a.id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Running agent sessions stop. Their history stays, and this account’s Claude Code sign-in is kept for when you switch back.")
            }
            .confirmationDialog("Sign out of \(app.account?.subtitle ?? "this account")?", isPresented: $confirmSignOut) {
                Button("Sign out", role: .destructive) {
                    Task { await app.signOut() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The account is removed from PullYard, and the Claude Code accounts linked to it are signed out. Other accounts and their Claude Code sign-ins are not affected.")
            }
    }
}

struct AccountSwitcherFooter: View {
    @Environment(AppModel.self) private var app
    var compact = false
    /// The glass sidebar's profile row (agents.html `.me`): 26 pt avatar, 13 pt semibold name,
    /// 11 pt dim handle, two 28 pt accent icon buttons with 15 pt glyphs.
    var glass = false
    @State private var pendingSwitch: GitAccount?
    @State private var confirmSignOut = false

    var body: some View {
        @Bindable var app = app
        if app.user != nil || app.account != nil {
            let name = app.user.map { $0.name ?? $0.login } ?? app.account?.name ?? app.account?.login ?? ""
            let avatar = app.user?.avatarUrl ?? app.account?.avatarUrl
            Group {
                if compact {
                    VStack(spacing: 10) {
                        Menu {
                            AccountMenuItems(pendingSwitch: $pendingSwitch, confirmSignOut: $confirmSignOut, showAdd: $app.showAddAccount)
                        } label: {
                            Image(systemName: "person.crop.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("\(name) — switch account")
                        .accessibilityLabel("Account \(name), switch account")
                        SettingsLink { Image(systemName: "gearshape") }.buttonStyle(.borderless).help("Settings (⌘,)").accessibilityLabel("Settings")
                    }
                    .frame(maxWidth: .infinity)
                } else if glass {
                    HStack(spacing: 9) {
                        Avatar(url: avatar, size: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name).font(.sy(size: 13, weight: .semibold)).foregroundStyle(Color.syText).lineLimit(1)
                            Text(app.accountSubtitle ?? app.account?.subtitle ?? "").font(.sy(size: 11)).foregroundStyle(Color.syDim).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        HStack(spacing: 2) {
                            Menu {
                                AccountMenuItems(pendingSwitch: $pendingSwitch, confirmSignOut: $confirmSignOut, showAdd: $app.showAddAccount)
                            } label: {
                                Self.glassGlyph("person.2")
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Switch account")
                            .accessibilityLabel("Switch account")
                            SettingsLink { Self.glassGlyph("gearshape") }
                                .buttonStyle(.plain)
                                .help("Settings (⌘,)")
                                .accessibilityLabel("Settings")
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Avatar(url: avatar, size: 24)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(name).font(.syCallout.weight(.medium)).lineLimit(1)
                            Text(app.accountSubtitle ?? app.account?.subtitle ?? "").font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1)
                        }
                        Spacer()
                        Menu {
                            AccountMenuItems(pendingSwitch: $pendingSwitch, confirmSignOut: $confirmSignOut, showAdd: $app.showAddAccount)
                        } label: {
                            Image(systemName: "person.2")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Switch account")
                        .accessibilityLabel("Switch account")
                        SettingsLink { Image(systemName: "gearshape") }.buttonStyle(.borderless).help("Settings (⌘,)").accessibilityLabel("Settings")
                    }
                }
            }
            .modifier(AccountDialogs(pendingSwitch: $pendingSwitch, confirmSignOut: $confirmSignOut, showAdd: $app.showAddAccount))
        }
    }

    private static func glassGlyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.syIcon(13, weight: .regular))
            .foregroundStyle(Color.syAccent)
            .frame(width: 28, height: 28)
            .contentShape(Circle())
    }
}

struct AddAccountSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add account").font(.syHeadline)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .glassSheetPills()
            .padding(.horizontal, 20)
            .padding(.top, 16)
            LoginView(embedded: true) { dismiss() }
        }
        .frame(width: 560, height: 620)
        .glassSheetBackground()
    }
}
