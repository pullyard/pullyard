import SwiftUI

struct MenuBarStatusAttach: ViewModifier {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            MenuBarStatusItem.shared.openWindow = { id in openWindow(id: id) }
            MenuBarStatusItem.shared.attach(app)
        }
    }
}

struct MenuBarView: View {
    @Environment(AppModel.self) private var app
    @State private var rows = RowAppearTracker()
    @State private var ready = false
    @State private var refreshing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 20, height: 20)
                Text("PullYard").font(.syHeadline).foregroundStyle(Color.syText)
                if app.phase == .loggedIn, let subtitle = app.accountSubtitle {
                    Text(subtitle).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.middle).help("\(app.provider.title) — \(subtitle)")
                }
                Spacer()
                if refreshing {
                    PYLoader(size: 16).accessibilityLabel("Refreshing")
                } else {
                    Button {
                        refreshing = true
                        Task {
                            await app.refreshBadges()
                            refreshing = false
                        }
                    } label: { Image(systemName: "arrow.clockwise").foregroundStyle(Color.syMuted) }
                        .buttonStyle(.borderless)
                        .disabled(app.phase != .loggedIn)
                        .help("Refresh")
                        .accessibilityLabel("Refresh")
                }
            }
            .padding(12)
            .background(Theme.isBrand ? Color.syBar : Color.clear)
            Rectangle().fill(Color.syLine).frame(height: 1)
            if let until = app.rateLimitedUntil {
                Label("\(app.provider.title) rate limit reached. Updates resume at \(until.formatted(date: .omitted, time: .shortened)).", systemImage: "hourglass")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                Rectangle().fill(Color.syLine).frame(height: 1)
            }
            if let error = app.syncError, app.rateLimitedUntil == nil {
                Label(RefreshFailure(error, rateLimitedUntil: nil).banner(service: app.provider.title, updated: app.lastBadgeRefresh), systemImage: "wifi.exclamationmark")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .help(RefreshText.withCode(error))
                Rectangle().fill(Color.syLine).frame(height: 1)
            }
            if let version = Updater.shared.availableVersion {
                Button {
                    openWindow(id: "update")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.sySky)
                        Text("Update to \(version)").foregroundStyle(Color.syText)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(MenuRowStyle())
                .padding(6)
                Rectangle().fill(Color.syLine).frame(height: 1)
            }
            if app.phase != .loggedIn {
                Button(app.phase == .locked ? "Unlock…" : "Sign in…") { show(nil) }.padding(12)
            } else if ready {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        agentsSection
                        let ready = app.myPRSummary.ready
                        if !ready.isEmpty {
                            readySection(ready)
                        }
                        section("Review requests", count: app.reviewRequestCount, items: app.reviewRequests, filter: .reviewRequested, empty: "No reviews waiting")
                        section("My open \(app.provider.requestShort)s", count: app.myPRCount, items: Array(app.myPRs.prefix(10)), filter: .mine, empty: "No open \(app.provider.requestShort)s")
                        if app.forge == nil || app.forgeCaps.hasInbox {
                            Button {
                                app.section = .notifications
                                show(nil)
                            } label: {
                                HStack(spacing: 8) {
                                    IconTile(systemImage: "bell.fill", color: .syAmber, size: 16)
                                    Text(app.forgeCaps.inboxTitle.flatMap { app.forge == nil ? nil : $0 } ?? "Notifications").foregroundStyle(Color.syText)
                                    Spacer()
                                    if app.unreadCount > 0 { ChipView(text: app.unreadCount >= GitHubAPI.notificationPageSize ? "\(GitHubAPI.notificationPageSize)+" : "\(app.unreadCount)", color: .syAmber) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(MenuRowStyle())
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 460)
            } else {
                Color.clear.frame(height: 120)
            }
            Rectangle().fill(Color.syLine).frame(height: 1)
            HStack {
                Button("Open window") { show(nil) }
                Spacer()
                Button("Buy me a pizza") { openInBrowser(Support.pizzaURL) }.foregroundStyle(Color.syMuted)
                Button("Quit") { NSApp.terminate(nil) }.foregroundStyle(Color.syMuted)
            }
            .buttonStyle(.borderless)
            .padding(12)
            .background(Theme.isBrand ? Color.syBar : Color.clear)
        }
        .frame(width: 380)
        .surface(.panel)
        .overlay(alignment: .bottom) { ToastBanner(bottomInset: 54) }
        .onAppear {
            rows.ingest((app.reviewRequests + app.myPRs).map(\.id), mode: .cascade)
            ready = true
        }
        .onChange(of: (app.reviewRequests + app.myPRs).map(\.id)) { _, ids in
            rows.ingest(ids, mode: .refresh)
        }
    }

    @ViewBuilder
    private func section(_ title: String, count: Int, items: [SearchItem], filter: PRFilter, empty: String) -> some View {
        Button {
            app.section = .prs(filter)
            show(nil)
        } label: {
            HStack(spacing: 6) {
                IconTile(systemImage: filter.tileIcon, color: filter.tint, size: 16)
                Text(title).font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                Spacer()
                Text("\(count)").font(.syCaption.weight(.semibold)).foregroundStyle(count > 0 ? filter.tint : Color.syDim)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowStyle())
        if items.isEmpty {
            ListEmptyNote(title: empty, compact: true).padding(.horizontal, 8).padding(.bottom, 2)
        }
        ForEach(items) { item in
            Button { open(item) } label: {
                HStack(alignment: .top, spacing: 8) {
                    StateBadge(state: item.visualState, compact: true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title).fontWeight(.medium).foregroundStyle(Color.syText).lineLimit(1)
                        (Text(item.repository.nameWithOwner) + Text(verbatim: "\(app.provider.numberPrefix)\(item.number)").foregroundColor(item.isPR ? item.visualState.color : nil) + Text(" · \(item.author?.login ?? "") · \(Fmt.rel(item.updatedAt))"))
                            .font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    CIIcon(state: item.ciState).font(.syCaption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MenuRowStyle())
            .help(item.title)
            .accessibilityLabel(menuLabel(item))
            .contextMenu {
                Button("Open in Browser") { openInBrowser(item.url) }
                Button("Copy Link") {
                    copyToPasteboard(item.url, announce: false)
                    app.showToast("Copied link")
                }
                if app.forge == nil {
                    Button("Copy Short Link") { app.copyShortLink(item.ref) }
                }
            }
            .rowAppear(item.id, rows, bleed: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        }
        Spacer().frame(height: 6)
    }

    @ViewBuilder
    private var agentsSection: some View {
        let tabs = app.claude.tabs.filter { $0.state == .waiting || $0.state == .working }.sorted { a, b in (a.state == .waiting ? 0 : 1) < (b.state == .waiting ? 0 : 1) }
        if !tabs.isEmpty {
            Button {
                app.section = .claude
                show(nil)
            } label: {
                HStack(spacing: 6) {
                    IconTile(systemImage: "terminal.fill", color: .syCoral, size: 16)
                    Text("Agents").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                    Spacer()
                    Text("\(tabs.count)").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syCoralInk)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MenuRowStyle())
            ForEach(tabs.prefix(5)) { tab in
                Button {
                    app.section = .claude
                    app.claude.selectedTabID = tab.id
                    show(nil)
                } label: {
                    HStack(spacing: 8) {
                        Group {
                            if tab.state == .waiting {
                                Image(systemName: "hand.raised.fill").foregroundStyle(Color.syCoral)
                            } else {
                                PYLoader(size: 12, label: "Agent working")
                            }
                        }
                        .font(.syIcon(10))
                        .frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tab.title).fontWeight(.medium).foregroundStyle(Color.syText).lineLimit(1)
                            Text(tab.state == .waiting ? tab.waitDetail : "Working")
                                .font(.syCaption)
                                .foregroundStyle(tab.state == .waiting ? Color.syCoralInk : Color.syMuted)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(MenuRowStyle())
                .help(tab.title)
            }
            Spacer().frame(height: 6)
        }
    }

    @ViewBuilder
    private func readySection(_ items: [SearchItem]) -> some View {
        Button {
            app.section = .prs(.mine)
            show(nil)
        } label: {
            HStack(spacing: 6) {
                IconTile(systemImage: "arrow.triangle.merge", color: .syGreen, size: 16)
                Text("Ready to merge").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                Spacer()
                Text("\(items.count)").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syGreen)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowStyle())
        ForEach(items.prefix(5)) { item in
            Button { open(item) } label: {
                HStack(alignment: .top, spacing: 8) {
                    StateBadge(state: item.visualState, compact: true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title).fontWeight(.medium).foregroundStyle(Color.syText).lineLimit(1)
                        Text((item.lastApproval?.nodes.first?.author?.login).map { "\(item.repository.nameWithOwner)\(app.provider.numberPrefix)\(item.number) · approved by @\($0)" } ?? "\(item.repository.nameWithOwner)\(app.provider.numberPrefix)\(item.number) · approved, checks green")
                            .font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MenuRowStyle())
            .help(item.title)
        }
        Spacer().frame(height: 6)
    }

    private func menuLabel(_ item: SearchItem) -> String {
        var parts = [item.title, "\(item.repository.nameWithOwner)\(app.provider.numberPrefix)\(item.number)"]
        if let login = item.author?.login, !login.isEmpty { parts.append("by \(login)") }
        parts.append(item.visualState.title)
        return parts.joined(separator: ", ")
    }

    private func open(_ item: SearchItem) {
        guard app.forge != nil else { return show(item.route) }
        openWindow(id: "main")
        if app.section == .claude || app.section == nil { app.section = .prs(app.forgeCaps.pullFilters.first ?? .mine) }
        app.forgeSelection = item
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openWindow(id: String) {
        MenuBarStatusItem.shared.close()
        MenuBarStatusItem.shared.openWindow?(id)
    }

    private func show(_ route: Route?) {
        openWindow(id: "main")
        if let route { app.open(route) }
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct MenuRowStyle: ButtonStyle {
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(hover || configuration.isPressed ? Color.syAccent.opacity(0.14) : .clear))
            .onHover { hover = $0 }
    }
}
