import SwiftUI

struct NotificationsView: View {
    @Environment(AppModel.self) private var app
    @State private var items: [NotificationThread] = []
    @State private var loading = false
    @State private var error: String?
    @State private var showAll = false
    @State private var selection: String?
    @State private var lastUpdated: Date?
    @State private var loadedKey: String?
    @State private var checkingCache = false
    @State private var rows = RowAppearTracker.shared("notifications")
    @State private var confirmMarkAll = false
    @State private var pendingDone: [String: Task<Void, Never>] = [:]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                // Glass: compact and leading like the Open/Closed/All control of the PR lists.
                ListStatePicker(selection: $showAll, options: [(false, "Unread"), (true, "All")], fill: !Theme.usesGlass)
                if Theme.usesGlass { Spacer(minLength: 0) }
            }
            .padding(.horizontal, Theme.usesGlass ? 2 : 10)
            .padding(.vertical, 8)
            if !Theme.usesGlass { Rectangle().fill(Color.syLine).frame(height: 1) }
            ColumnList(selection: $selection, items: items, value: \.id) {
                if let error, !items.isEmpty { ListErrorNote(message: error) { await load() } }
                ForEach(items) { n in
                    NotificationRow(item: n, onDone: { requestDone(n) })
                        .rowAppear(n.id, rows)
                        .tag(n.id)
                        .glassListRow(selected: selection == n.id, trailing: 12) { selection = n.id }
                        .simultaneousGesture(TapGesture(count: 2).onEnded { open(n) })
                        .contextMenu {
                            if n.unread { Button("Mark as Read") { Task { await markRead(n) } } }
                            Button("Mark as Done") { requestDone(n) }
                            Button("Open in Browser") { openInBrowser(n.webURL) }
                            if let ref = ShortLink.ref(route: n.route) {
                                Button("Copy Short Link") { app.copyShortLink(ref) }
                            }
                        }
                }
            }
            .overlay {
                if loading && !checkingCache && items.isEmpty {
                    SkeletonRows()
                } else if let error, items.isEmpty {
                    ListErrorNote(message: error, centered: true) { await load() }
                } else if items.isEmpty, !loading {
                    ListEmptyNote(
                        title: showAll ? "No notifications" : "All caught up",
                        message: showAll ? "Activity on your repositories shows up here." : "You’ve read everything. New activity shows up here."
                    )
                }
            }
            .onKeyPress(.return) {
                guard let n = selected else { return .ignored }
                open(n)
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "e")) { _ in
                guard let n = selected else { return .ignored }
                requestDone(n)
                return .handled
            }
            .liveRefresh(updated: lastUpdated, refreshing: loading, error: items.isEmpty ? nil : error, delta: rows.lastDelta) { await load() }
            if items.count >= GitHubAPI.notificationPageSize {
                Text("Showing the latest \(items.count) notifications. Mark some as done to see older ones.")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            if let n = selected, n.route == nil {
                HStack(spacing: 8) {
                    Image(systemName: "safari").foregroundStyle(Color.syMuted)
                    Text("This notification opens in the browser").font(.syCallout).foregroundStyle(Color.syMuted).lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Open") { openExternal(n) }.controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .overlay(alignment: .top) { if !Theme.usesGlass { Rectangle().fill(Color.syLine).frame(height: 1) } }
                .background { if Theme.usesGlass { GlassBannerBackground(color: .syMuted).padding(.horizontal, 2).padding(.vertical, 2) } }
            }
        }
        .columnTitle("Notifications", subtitle: subtitle)
        .panelToolbar {
            ToolbarItem {
                Button { confirmMarkAll = true } label: { Label("Mark all read", systemImage: "checkmark.circle") }
                    .help("Mark all as read")
                    .disabled(!items.contains { $0.unread })
            }
        }
        .task(id: "\(showAll)|\(app.cacheAccount ?? "")") { await load() }
        .onChange(of: app.refreshTick) { Task { await load() } }
        .onLiveTick { await load(live: true) }
        .onChange(of: selection) { _, id in
            guard let id, let n = items.first(where: { $0.id == id }) else { return }
            guard let route = n.route else { return }
            app.select(route)
        }
        .confirmationDialog("Mark all notifications as read?", isPresented: $confirmMarkAll) {
            Button("Mark all as read") { Task { await markAll() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(items.count >= GitHubAPI.notificationPageSize ? "This also marks notifications that aren’t loaded in this list." : "Every unread notification is marked as read.")
        }
    }

    private var subtitle: String {
        let unread = items.filter(\.unread).count
        if showAll { return items.isEmpty ? "" : plural(items.count, "notification", "notifications") + (unread > 0 ? " · \(unread) unread" : "") }
        return unread == 0 ? "All caught up" : "\(unread) unread"
    }

    private var selected: NotificationThread? {
        selection.flatMap { id in items.first { $0.id == id } }
    }

    private func open(_ n: NotificationThread) {
        guard let route = n.route else { return openExternal(n) }
        app.select(route)
        if n.unread { Task { await markRead(n, quiet: true) } }
    }

    private func openExternal(_ n: NotificationThread) {
        openInBrowser(n.webURL)
        if n.unread { Task { await markRead(n, quiet: true) } }
    }

    private static func cacheKey(_ all: Bool) -> String {
        "notifications|\(all ? "all" : "unread")"
    }

    private func load(live: Bool = false) async {
        guard let api = app.api else { return }
        let all = showAll
        let account = app.cacheAccount
        let key = Self.cacheKey(all)
        let viewKey = "\(account ?? "")|\(key)"
        loading = true
        defer { loading = false }
        async let request = api.notifications(all: all, live: live)
        if loadedKey != viewKey {
            checkingCache = true
            let snap = await ListCache.load([NotificationThread].self, account: account, key: key)
            checkingCache = false
            if let snap, all == showAll, app.api === api {
                rows.ingest(snap.value.map(\.id), mode: .silent, signatures: Dictionary(snap.value.map { ($0.id, "\($0.updatedAt.timeIntervalSince1970)") }, uniquingKeysWith: { a, _ in a }))
                loadedKey = viewKey
                items = snap.value
                lastUpdated = snap.saved
            } else if loadedKey?.hasPrefix("\(account ?? "")|") != true {
                items = []
                lastUpdated = nil
            }
        }
        do {
            let fetched = try await request
            guard all == showAll, app.api === api else { return }
            rows.ingest(fetched.map(\.id), mode: loadedKey == viewKey ? .refresh : .cascade, signatures: Dictionary(fetched.map { ($0.id, "\($0.updatedAt.timeIntervalSince1970)") }, uniquingKeysWith: { a, _ in a }))
            loadedKey = viewKey
            items = fetched
            lastUpdated = Date()
            ListCache.save(fetched, account: account, key: key)
            if !showAll { app.unreadCount = items.count }
            error = nil
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }

    private func markRead(_ n: NotificationThread, quiet: Bool = false) async {
        guard let api = app.api else { return }
        do { try await api.markNotificationRead(n.id) } catch {
            if !quiet, !isCancellation(error) { app.showToast("Couldn’t mark as read: \(error.localizedDescription)", isError: true) }
            return
        }
        if let i = items.firstIndex(where: { $0.id == n.id }) { items[i].unread = false }
        app.unreadCount = max(0, app.unreadCount - 1)
        persistChange()
    }

    private func persistChange() {
        let account = app.cacheAccount
        ListCache.save(showAll ? items : items.filter(\.unread), account: account, key: Self.cacheKey(showAll))
        ListCache.remove(account: account, key: Self.cacheKey(!showAll))
    }

    private func requestDone(_ n: NotificationThread) {
        guard pendingDone[n.id] == nil, let index = items.firstIndex(where: { $0.id == n.id }) else { return }
        let next = items.indices.contains(index + 1) ? items[index + 1].id : (index > 0 ? items[index - 1].id : nil)
        withAnimation(Motion.quick) { _ = items.remove(at: index) }
        if selection == n.id { selection = next }
        if n.unread { app.unreadCount = max(0, app.unreadCount - 1) }
        pendingDone[n.id] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            pendingDone[n.id] = nil
            await commitDone(n, at: index)
        }
        app.showToast("Done · \(n.subject.title)", action: ToastAction(title: "Undo") {
            pendingDone[n.id]?.cancel()
            pendingDone[n.id] = nil
            withAnimation(Motion.quick) { items.insert(n, at: min(index, items.count)) }
            if n.unread { app.unreadCount += 1 }
        })
    }

    private func commitDone(_ n: NotificationThread, at index: Int) async {
        guard let api = app.api else { return }
        do { try await api.markNotificationDone(n.id) } catch {
            if isCancellation(error) { return }
            app.showToast("Couldn’t mark as done: \(error.localizedDescription)", isError: true)
            withAnimation(Motion.quick) { items.insert(n, at: min(index, items.count)) }
            if n.unread { app.unreadCount += 1 }
            return
        }
        persistChange()
    }

    private func markAll() async {
        guard let api = app.api else { return }
        do { try await api.markAllNotificationsRead() } catch {
            if !isCancellation(error) { app.showToast("Couldn’t mark all as read: \(error.localizedDescription)", isError: true) }
            return
        }
        for i in items.indices { items[i].unread = false }
        app.unreadCount = 0
        persistChange()
    }
}

struct NotificationRow: View {
    let item: NotificationThread
    var onDone: (() -> Void)?
    @State private var hovering = false

    private var repoName: String {
        item.repository.fullName.split(separator: "/").last.map(String.init) ?? item.repository.fullName
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(item.unread ? Color.sySky : .clear).frame(width: 7, height: 7).padding(.top, Theme.usesGlass ? 7.5 : 6).accessibilityLabel("Unread").accessibilityHidden(!item.unread)
            typeGlyph
                .accessibilityLabel(typeTitle)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.subject.title).font(.syBody)
                    .lineLimit(2)
                    .fontWeight(item.unread ? .semibold : .regular)
                    .foregroundStyle(item.unread ? Color.syText : Color.syMuted)
                HStack(spacing: 5) {
                    Text(repoName).lineLimit(1).truncationMode(.middle).foregroundStyle(Color.syMuted)
                    Text("·").foregroundStyle(Color.syDim)
                    Text(reason).lineLimit(1).foregroundStyle(reasonColor).layoutPriority(1)
                    Text("·").foregroundStyle(Color.syDim)
                    Text(Fmt.rel(item.updatedAt)).lineLimit(1).fixedSize().foregroundStyle(Color.syDim)
                }
                .font(.syCaption)
                .help(item.repository.fullName)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .overlay(alignment: .trailing) {
            if let onDone, hovering {
                Button(action: onDone) {
                    Image(systemName: "checkmark")
                        .font(.syIcon(11))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.syMuted)
                .modifier(DoneButtonChrome())
                .help("Done (E)")
                .accessibilityLabel("Done")
            }
        }
        .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.micro)) { hovering = h } }
    }

    /// Glass: the same 22pt tinted circle tile as the PR rows' `StateBadge`; otherwise the old
    /// bare glyph.
    @ViewBuilder
    private var typeGlyph: some View {
        if Theme.usesGlass {
            Image(systemName: icon)
                .font(.syIcon(11))
                .foregroundStyle(Color.syMuted)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.syMuted.opacity(Tint.tile)))
        } else {
            Image(systemName: icon)
                .font(.syIcon(12, weight: .regular))
                .foregroundStyle(Color.syMuted)
                .frame(width: 16, height: 18)
        }
    }

    private var icon: String {
        switch item.subject.type {
        case "PullRequest": return "arrow.triangle.pull"
        case "Issue": return "smallcircle.filled.circle"
        case "Release": return "tag"
        case "Discussion": return "bubble.left.and.bubble.right"
        case "CheckSuite": return "xmark.octagon"
        case "Commit": return "point.3.connected.trianglepath.dotted"
        default: return "bell"
        }
    }

    private var typeTitle: String {
        switch item.subject.type {
        case "PullRequest": return "Pull request"
        case "Issue": return "Issue"
        case "Release": return "Release"
        case "Discussion": return "Discussion"
        case "CheckSuite": return "Check suite"
        case "Commit": return "Commit"
        default: return "Notification"
        }
    }

    private var color: Color {
        switch item.subject.type {
        case "PullRequest": return .syViolet
        case "Issue": return .syGreen
        case "Release": return .syTeal
        case "Discussion": return .syIndigo
        case "CheckSuite": return .syRed
        case "Commit": return .sySky
        default: return .syAmber
        }
    }

    private var reasonColor: Color {
        switch item.reason {
        case "review_requested": return .sySky
        case "mention", "team_mention": return .syAmber
        case "security_alert": return .syRed
        default: return .syMuted
        }
    }

    private var reason: String {
        switch item.reason {
        case "review_requested": return "review requested"
        case "mention": return "mention"
        case "team_mention": return "team mention"
        case "author": return "author"
        case "comment": return "comment"
        case "assign": return "assigned"
        case "state_change": return "state change"
        case "subscribed": return "subscribed"
        case "ci_activity": return "CI"
        case "manual": return "subscribed"
        case "security_alert": return "security alert"
        default: return item.reason
        }
    }
}

/// The row's hover "Done" button: a raised capsule pill under glass, the old raised square
/// otherwise.
private struct DoneButtonChrome: ViewModifier {
    func body(content: Content) -> some View {
        if Theme.usesGlass {
            content.glassPill(height: 22, horizontal: 2)
        } else {
            content
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.syRaised))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.syLine))
        }
    }
}
