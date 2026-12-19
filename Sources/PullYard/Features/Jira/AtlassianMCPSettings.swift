import SwiftUI

/// Settings → Integrations: Atlassian accounts signed in through the browser, each handed to
/// agent sessions as its own MCP server with Atlassian's full Jira and Confluence tools.
struct AtlassianMCPSection: View {
    @State private var store = AtlassianMCPAccounts.shared
    @State private var signIn: Task<Void, Never>?
    @State private var signingInFor: String?
    @State private var error: String?
    @State private var renaming: String?
    @State private var draftName = ""
    @State private var removing: AtlassianMCPAccount?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in to Atlassian in your browser to give agents read and write access to Jira and Confluence. Add as many accounts as you need: each one becomes its own MCP server in agent sessions, so work and client accounts sit side by side.")
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
            ForEach(store.accounts) { a in
                row(a)
            }
            HStack(spacing: 10) {
                if signIn != nil {
                    WakeLoader()
                    Text("Waiting for you to finish signing in in the browser…").font(.syCaption).foregroundStyle(Color.syMuted)
                    Button("Cancel") { signIn?.cancel() }.controlSize(.small)
                } else {
                    Button { start(replacing: nil) } label: {
                        Label(store.accounts.isEmpty ? "Sign in with Atlassian" : "Add Atlassian account", systemImage: "plus")
                    }
                    .controlSize(.small)
                    if !store.accounts.isEmpty {
                        Button("Use another Atlassian login…") { start(replacing: nil, anotherLogin: true) }
                            .buttonStyle(.link)
                            .help("Signs the browser out of Atlassian first, so you can sign in as a different account.")
                    }
                }
            }
            if !store.accounts.isEmpty {
                Text("“Use another Atlassian login” signs the browser out of Atlassian first, so you can sign in as your other account; sign back in to Jira in the browser afterwards. New sessions pick up added accounts; running sessions keep the ones they started with.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.syCaption).foregroundStyle(Color.syRed).textSelection(.enabled)
            }
        }
        .confirmationDialog("Remove \(removing?.name ?? "this account")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let id = removing?.id { store.remove(id) }
                removing = nil
            }
        } message: {
            Text("Its sign-in is deleted from the Keychain and new agent sessions no longer get this MCP server.")
        }
    }

    private func row(_ a: AtlassianMCPAccount) -> some View {
        let signedIn = store.hasCredentials(a.id)
        return HStack(spacing: 10) {
            Image(systemName: signedIn ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(signedIn ? Color.syGreen : Color.syAmber)
            VStack(alignment: .leading, spacing: 1) {
                if renaming == a.id {
                    TextField("Name", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { store.rename(a.id, to: draftName); renaming = nil }
                        .onExitCommand { renaming = nil }
                } else {
                    HStack(spacing: 6) {
                        Text(a.name).foregroundStyle(Color.syText)
                        if let who = a.email ?? a.displayName { Text(who).font(.syCaption).foregroundStyle(Color.syMuted) }
                    }
                }
                Text(subtitle(a)).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1)
                    .help(a.sites.joined(separator: "\n"))
            }
            Spacer()
            if signingInFor == a.id { WakeLoader() }
            Menu {
                Button("Rename…") { draftName = a.name; renaming = a.id }
                Button("Sign In Again…") { start(replacing: a.id) }.disabled(signIn != nil)
                Button("Sign In Again with Another Login…") { start(replacing: a.id, anotherLogin: true) }.disabled(signIn != nil)
                Button("Refresh Sites") { Task { await store.describe(a.id) } }.disabled(!signedIn)
                Divider()
                Button("Remove…", role: .destructive) { removing = a }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Actions for \(a.name)")
        }
    }

    private func subtitle(_ a: AtlassianMCPAccount) -> String {
        var parts = ["MCP: \(a.serverName)"]
        let hosts = a.sites.compactMap { URL(string: $0)?.host }
        if !hosts.isEmpty { parts.append(hosts.prefix(3).joined(separator: ", ") + (hosts.count > 3 ? " +\(hosts.count - 3)" : "")) }
        if !store.hasCredentials(a.id) { parts.append("signed out") }
        return parts.joined(separator: " · ")
    }

    private func start(replacing id: String?, anotherLogin: Bool = false) {
        error = nil
        signingInFor = id
        signIn = Task {
            do {
                try await store.signIn(replacing: id, anotherLogin: anotherLogin)
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
            signIn = nil
            signingInFor = nil
        }
    }
}
