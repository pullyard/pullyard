import SwiftUI

struct ForgeInboxView: View {
    @Environment(AppModel.self) private var app
    @State private var items: [ForgeNotification] = []
    @State private var loading = false
    @State private var refreshing = false
    @State private var error: String?
    @State private var updated: Date?
    @State private var selection: String?

    var body: some View {
        ColumnList(selection: $selection, items: items, value: \.id) {
            ForEach(items) { n in
                ForgeNotificationRow(notification: n) {
                    Task { await markDone(n) }
                }
                .contentShape(Rectangle())
                .tag(n.id)
                .simultaneousGesture(TapGesture(count: 2).onEnded { openInBrowser(n.url) })
                .contextMenu {
                    Button("Open in Browser") { openInBrowser(n.url) }
                    Button("Copy Link") { copyToPasteboard(n.url) }
                    Button("Mark as Done") { Task { await markDone(n) } }
                }
                .glassListRow(selected: selection == n.id) { selection = n.id }
            }
        }
        .overlay {
            if loading && items.isEmpty {
                SkeletonRows()
            } else if let error, items.isEmpty {
                ListErrorNote(message: error, centered: true) { await load() }
            } else if items.isEmpty, !loading {
                ListEmptyNote(title: "All caught up", message: "New review requests and mentions show up here.")
            }
        }
        .onKeyPress(.return) {
            guard let n = items.first(where: { $0.id == selection }) else { return .ignored }
            openInBrowser(n.url)
            return .handled
        }
        .liveRefresh(updated: updated, refreshing: refreshing, error: items.isEmpty ? nil : error) {
            await load()
        }
        .columnTitle(app.forgeCaps.inboxTitle ?? "Inbox", subtitle: items.isEmpty ? "" : plural(items.count, "item", "items"))
        .task(id: app.account?.id) {
            loading = true
            await load()
            loading = false
        }
        .onChange(of: app.refreshTick) { Task { await load() } }
        .onLiveTick { await load() }
    }

    private func load() async {
        guard let forge = app.forge else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let fresh = try await forge.notifications()
            guard app.forge === forge else { return }
            items = fresh
            app.unreadCount = fresh.filter(\.unread).count
            updated = Date()
            error = nil
        } catch {
            if !isCancellation(error) { self.error = error.localizedDescription }
        }
    }

    private func markDone(_ n: ForgeNotification) async {
        guard let forge = app.forge else { return }
        do {
            try await forge.markDone(n)
            withAnimation(Motion.quick) { items.removeAll { $0.id == n.id } }
            app.unreadCount = items.filter(\.unread).count
        } catch {
            app.showToast(error.localizedDescription, isError: true)
        }
    }
}

struct ForgeNotificationRow: View {
    let notification: ForgeNotification
    let onDone: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(url: notification.author?.avatarUrl, size: 22, ring: true)
            VStack(alignment: .leading, spacing: 3) {
                Text(notification.title).font(.syBody).fontWeight(.medium).lineLimit(2).foregroundStyle(Color.syText).help(notification.title)
                HStack(spacing: 5) {
                    Text(notification.reason).foregroundStyle(Color.syAccent)
                    if !notification.repo.isEmpty {
                        Text("·")
                        Text(notification.repo).lineLimit(1)
                    }
                    Text("·")
                    Text(Fmt.rel(notification.updatedAt))
                }
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                if let author = notification.author {
                    Text("\(notification.kind) · @\(author.login)").font(.syCaption).foregroundStyle(Color.syDim)
                }
            }
            Spacer(minLength: 4)
            Button(action: onDone) {
                Image(systemName: "checkmark.circle")
            }
            .buttonStyle(.borderless)
            .help("Mark as done")
            .accessibilityLabel("Mark as done")
            .opacity(hovering ? 1 : 0.45)
        }
        .padding(.vertical, 5)
        .onScrollSafeHover { hovering = $0 }
    }
}

struct ForgeReposView: View {
    @Environment(AppModel.self) private var app
    @State private var repos: [ForgeRepo] = []
    @State private var loading = false
    @State private var error: String?
    @State private var text = ""
    @State private var updated: Date?
    @State private var selection: String?

    private var visible: [ForgeRepo] {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return repos }
        return repos.filter { $0.fullName.lowercased().contains(q) || ($0.description?.lowercased().contains(q) ?? false) }
    }

    var body: some View {
        ColumnList(selection: $selection, items: visible, value: \.id) {
            ForEach(visible) { repo in
                ForgeRepoRow(repo: repo)
                    .contentShape(Rectangle())
                    .tag(repo.id)
                    .simultaneousGesture(TapGesture(count: 2).onEnded { openInBrowser(repo.url) })
                    .contextMenu {
                        Button("Open in Browser") { openInBrowser(repo.url) }
                        Button("Copy Link") { copyToPasteboard(repo.url) }
                        Button("Copy Name") { copyToPasteboard(repo.fullName) }
                    }
                    .glassListRow(selected: selection == repo.id) { selection = repo.id }
            }
        }
        .overlay {
            if loading && repos.isEmpty {
                SkeletonRows(avatar: false)
            } else if let error, repos.isEmpty {
                ListErrorNote(message: error, centered: true) { await load() }
            } else if visible.isEmpty, !loading {
                ListEmptyNote(title: "No \(app.provider.repositoriesTitle.lowercased())", message: "\(app.provider.repositoriesTitle) you can access show up here.", filter: text.trimmingCharacters(in: .whitespaces)) { text = "" }
            }
        }
        .onKeyPress(.return) {
            guard let repo = visible.first(where: { $0.id == selection }) else { return .ignored }
            openInBrowser(repo.url)
            return .handled
        }
        .liveRefresh(updated: updated, refreshing: loading, error: repos.isEmpty ? nil : error) {
            await load()
        }
        .toolbarSearch(text: $text, prompt: "Filter \(app.provider.repositoriesTitle.lowercased())")
        .columnTitle(app.provider.repositoriesTitle, subtitle: repos.isEmpty ? "" : plural(repos.count, app.provider == .gitlab ? "project" : "repository", app.provider == .gitlab ? "projects" : "repositories"))
        .task(id: app.account?.id) { await load() }
        .onChange(of: app.refreshTick) { Task { await load() } }
    }

    private func load() async {
        guard let forge = app.forge else { return }
        loading = true
        defer { loading = false }
        do {
            let fresh = try await forge.repositories()
            guard app.forge === forge else { return }
            repos = fresh
            updated = Date()
            error = nil
        } catch {
            if !isCancellation(error) { self.error = error.localizedDescription }
        }
    }
}

struct ForgeRepoRow: View {
    let repo: ForgeRepo

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(repo.fullName).font(.syBody).fontWeight(.medium).lineLimit(1).foregroundStyle(Color.syText)
                    if repo.isPrivate { Image(systemName: "lock.fill").font(.syIcon(10, weight: .medium)).foregroundStyle(Color.syDim).accessibilityLabel("Private") }
                }
                if let d = repo.description, !d.isEmpty {
                    Text(d).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(2)
                }
                HStack(spacing: 8) {
                    if let branch = repo.defaultBranch {
                        Label(branch, systemImage: "arrow.triangle.branch")
                    }
                    if let stars = repo.stars, stars > 0 {
                        Label("\(stars)", systemImage: "star")
                    }
                    if let updated = repo.updatedAt {
                        Text("updated \(Fmt.rel(updated))")
                    }
                }
                .font(.syCaption)
                .foregroundStyle(Color.syDim)
            }
        }
        .padding(.vertical, 5)
    }
}
