import SwiftUI

enum OverviewTileKind: String, CaseIterable, Identifiable {
    case mine, readyToMerge, failing, changesRequested, assigned, mentioned, reviewed, inbox

    var id: String { rawValue }

    static let needsYou: [OverviewTileKind] = [.failing, .changesRequested, .readyToMerge, .assigned, .mentioned, .inbox]

    var label: String {
        switch self {
        case .mine: return "created by me"
        case .readyToMerge: return "ready to merge"
        case .failing: return "failing checks"
        case .changesRequested: return "changes requested"
        case .assigned: return "assigned to me"
        case .mentioned: return "mentioned"
        case .reviewed: return "reviewed by me"
        case .inbox: return "unread notifications"
        }
    }

    var zeroPhrase: String {
        switch self {
        case .failing: return "nothing failing"
        case .changesRequested: return "no changes requested"
        case .readyToMerge: return "nothing ready to merge"
        case .assigned: return "nothing assigned"
        case .mentioned: return "no mentions"
        case .inbox: return "no unread notifications"
        case .mine: return "no open pull requests"
        case .reviewed: return "nothing reviewed"
        }
    }

    var countTint: Color {
        switch self {
        case .failing: return .syRed
        case .changesRequested: return .syAmberInk
        case .readyToMerge: return .syGreen
        default: return .syText
        }
    }

    var title: String {
        switch self {
        case .mine: return "My pull requests"
        case .readyToMerge: return "Ready to merge"
        case .failing: return "Failing checks"
        case .changesRequested: return "Changes requested"
        case .assigned: return "Assigned to me"
        case .mentioned: return "Mentioned"
        case .reviewed: return "Reviewed by me"
        case .inbox: return "Unread notifications"
        }
    }

    var symbol: String {
        switch self {
        case .mine: return "person.fill"
        case .readyToMerge: return "arrow.triangle.merge"
        case .failing: return "xmark.octagon.fill"
        case .changesRequested: return "arrow.uturn.backward.circle.fill"
        case .assigned: return "person.badge.clock.fill"
        case .mentioned: return "at"
        case .reviewed: return "checkmark.bubble.fill"
        case .inbox: return "tray.full.fill"
        }
    }

    var tint: Color {
        switch self {
        case .mine: return .syViolet
        case .readyToMerge: return .syGreen
        case .failing: return .syRed
        case .changesRequested: return .syAmberInk
        case .assigned: return .syTeal
        case .mentioned: return .syIndigo
        case .reviewed: return .sySky
        case .inbox: return .sySlate
        }
    }

    var refine: String? {
        switch self {
        case .readyToMerge: return "review:approved"
        case .changesRequested: return "review:changes_requested"
        default: return nil
        }
    }

    var section: SidebarSection {
        switch self {
        case .mine, .readyToMerge, .failing, .changesRequested: return .prs(.mine)
        case .assigned: return .prs(.assigned)
        case .mentioned: return .prs(.mentioned)
        case .reviewed: return .prs(.reviewed)
        case .inbox: return .notifications
        }
    }

    var query: String? {
        switch self {
        case .mine, .inbox, .readyToMerge, .failing, .changesRequested: return nil
        case .assigned: return "\(PRFilter.assigned.query) is:pr is:open archived:false"
        case .mentioned: return "\(PRFilter.mentioned.query) is:pr is:open archived:false"
        case .reviewed: return "\(PRFilter.reviewed.query) is:pr is:open archived:false"
        }
    }
}

struct OverviewPeek: Hashable {
    let number: Int
    let title: String
    let repo: String

    var route: Route? { RepoRef(full: repo).map { .pr(ItemRef(repo: $0, number: number)) } }
}

@Observable
@MainActor
final class OverviewModel {
    static let shared = OverviewModel()

    var counts: [OverviewTileKind: Int] = [:]
    var peeks: [OverviewTileKind: [OverviewPeek]] = [:]
    var loading = false
    var lastUpdated: Date?
    var error: String?

    func load(api: GitHubAPI?, force: Bool = false) async {
        guard let api, !loading else { return }
        if !force, let lastUpdated, Date().timeIntervalSince(lastUpdated) < 120, !counts.isEmpty { return }
        loading = true
        defer { loading = false }
        let kinds = OverviewTileKind.allCases.filter { $0.query != nil }
        let fields = kinds.map { kind in
            let first = OverviewTileKind.needsYou.contains(kind) ? 2 : 0
            return "\(kind.rawValue): search(type: ISSUE, first: \(first), query: $\(kind.rawValue)) { issueCount nodes { ... on PullRequest { number title repository { nameWithOwner } } } }"
        }.joined(separator: " ")
        let params = kinds.map { "$\($0.rawValue): String!" }.joined(separator: ", ")
        let query = "query(\(params)) { \(fields) }"
        var vars: [String: Any?] = [:]
        for kind in kinds { vars[kind.rawValue] = kind.query.map { "\($0) sort:updated-desc" } }
        struct Repo: Decodable { let nameWithOwner: String? }
        struct Node: Decodable { let number: Int?; let title: String?; let repository: Repo? }
        struct Count: Decodable { let issueCount: Int; let nodes: [Node?]? }
        do {
            let result: [String: Count] = try await api.graphQL(query, vars)
            for kind in kinds {
                guard let hit = result[kind.rawValue] else { continue }
                counts[kind] = hit.issueCount
                peeks[kind] = (hit.nodes ?? []).compactMap { node in
                    guard let node, let number = node.number, let title = node.title, let repo = node.repository?.nameWithOwner else { return nil }
                    return OverviewPeek(number: number, title: title, repo: repo)
                }
            }
            error = nil
            lastUpdated = Date()
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }
}

struct OverviewView: View {
    @Environment(AppModel.self) private var app
    @State private var model = OverviewModel.shared

    var body: some View {
        PYScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                hero
                needsYou
                agentsCard
                WeeklyRecapLine()
                FirstRunChecklist(fullWidth: true)
                recentStrip
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
            .frame(maxWidth: 1080, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        // Glass: the shell's content layer shows through (same hue as the panels, never black).
        .background { if !Theme.usesGlass { Color.syPanel.ignoresSafeArea() } }
        .columnTitle("Overview", subtitle: subtitle)
        .panelToolbar {
            ToolbarItem(placement: .primaryAction) {
                RefreshPill(updated: model.lastUpdated, refreshing: model.loading, error: model.error) {
                    Task { await reload(force: true) }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Copy My Status for Standup") { app.copyStandup() }
                        .disabled(app.phase != .loggedIn)
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .help("Copy your open pull requests as Markdown")
            }
        }
        .task(id: "\(app.cacheAccount ?? "")|\(app.api != nil)") {
            await reload(force: model.counts.isEmpty)
        }
        .onChange(of: app.refreshTick) { Task { await reload(force: true) } }
    }

    private var needsTotal: Int {
        OverviewTileKind.needsYou.reduce(0) { $0 + (count($1) ?? 0) }
    }

    private var subtitle: String {
        if model.counts.isEmpty { return model.loading ? "Loading…" : "" }
        let prefix = app.provider.numberPrefix
        let requests = app.provider.requestTitle + "s"
        let summary = app.myPRSummary
        if summary.failing.count == 1, let one = summary.failing.first { return "\(prefix)\(one.number) has failing checks" }
        if summary.failing.count > 1 { return "\(summary.failing.count) \(requests) have failing checks" }
        if app.reviewRequestCount > 0 { return reviewsLine(app.reviewRequestCount, oldest: oldestReview) }
        if summary.ready.count == 1, let one = summary.ready.first { return "\(prefix)\(one.number) is ready to merge" }
        if summary.ready.count > 1 { return "\(summary.ready.count) \(requests) are ready to merge" }
        if summary.changesRequested.count == 1, let one = summary.changesRequested.first { return "Changes requested on \(prefix)\(one.number)" }
        let total = needsTotal
        return total == 0 ? "Nothing needs you right now" : plural(total, "item needs you", "items need you")
    }

    private var oldestReview: SearchItem? {
        app.reviewRequests.min { $0.createdAt < $1.createdAt }
    }

    private func reviewsLine(_ count: Int, oldest: SearchItem?) -> String {
        let base = plural(count, "review waits", "reviews wait") + " for you"
        guard let oldest else { return base }
        return base + " · oldest \(Fmt.age(oldest.createdAt))"
    }

    private func reload(force: Bool) async {
        await model.load(api: app.api, force: force)
    }

    private func count(_ kind: OverviewTileKind) -> Int? {
        switch kind {
        case .mine: return app.myPRCount
        case .inbox: return app.unreadCount
        case .failing: return app.myPRSummary.failing.count
        case .readyToMerge: return app.myPRSummary.ready.count
        case .changesRequested: return app.myPRSummary.changesRequested.count
        default: return model.counts[kind]
        }
    }

    private func peeks(_ kind: OverviewTileKind) -> [OverviewPeek] {
        let summary = app.myPRSummary
        let items: [SearchItem]
        switch kind {
        case .failing: items = summary.failing
        case .readyToMerge: items = summary.ready
        case .changesRequested: items = summary.changesRequested
        default: return model.peeks[kind] ?? []
        }
        return items.prefix(2).map { OverviewPeek(number: $0.number, title: $0.title, repo: $0.repository.nameWithOwner) }
    }

    private func open(_ kind: OverviewTileKind) {
        let key = "search|pr|\(PRFilter.mine.query)"
        if kind.section == .prs(.mine) {
            ListFilterMemory.text[key] = kind.refine
        }
        app.section = kind.section
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(greeting), \(firstName)")
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
            Text(Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                .font(.system(size: TextZoom.shared.size(28), weight: .medium, design: .serif))
                .foregroundStyle(Color.syText)
            SinceAwayLine()
                .padding(.top, 4)
        }
    }

    private var firstName: String {
        let name = app.user?.name?.split(separator: " ").first.map(String.init)
        return name ?? app.user?.login ?? "Reviewer"
    }

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: return "Good morning"
        case 12..<18: return "Good afternoon"
        default: return "Good evening"
        }
    }

    @ViewBuilder
    private var hero: some View {
        let waiting = app.reviewRequests
        let count = app.reviewRequestCount
        if count == 0 {
            CalmWatersHero(cleared: Harbor.shared.clearedToday, serial: Harbor.shared.clearSerial, calm: !model.counts.isEmpty && needsTotal == 0)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Button { app.section = .prs(.reviewRequested) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("\(count)")
                            .font(.system(size: TextZoom.shared.size(48), weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.syAccent)
                            .countTransition(count)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(count == 1 ? "review waits for you" : "reviews wait for you")
                                .font(.sy(size: 18, weight: .semibold))
                                .foregroundStyle(Color.syText)
                            if let oldest = oldestReview {
                                Text("Waiting longest: \(app.provider.numberPrefix)\(oldest.number) · \(Fmt.age(oldest.createdAt))")
                                    .font(.syCallout)
                                    .foregroundStyle(Color.syMuted)
                                    .help("\(oldest.repository.nameWithOwner)\(app.provider.numberPrefix)\(oldest.number) · \(oldest.title)")
                            }
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            Text("Start reviewing")
                            Image(systemName: "chevron.right")
                        }
                        .font(.syCallout.weight(.semibold))
                        .foregroundStyle(Color.syLink)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                if !waiting.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(waiting.prefix(5).enumerated()), id: \.element.id) { index, item in
                            if index > 0 { OverviewDivider() }
                            OverviewRow(item: item) { app.open(item.route) }
                        }
                    }
                    if waiting.count > 5 {
                        Button("Show all \(count)") { app.section = .prs(.reviewRequested) }
                            .buttonStyle(.link)
                            .font(.syCallout)
                    }
                }
            }
            .padding(20)
            .overviewCard()
        }
    }

    @ViewBuilder
    private var needsYou: some View {
        let active = OverviewTileKind.needsYou.filter { (count($0) ?? 0) > 0 }
        let quiet = OverviewTileKind.needsYou.filter { count($0) == 0 }
        let fixable = app.fixableNow
        VStack(alignment: .leading, spacing: 8) {
            Text("Needs you")
                .font(.sySubheadline.weight(.medium))
                .foregroundStyle(Color.syMuted)
            if model.counts.isEmpty {
                Text(model.loading ? "Loading…" : (model.error.map { "Couldn’t load this. \($0)" } ?? ""))
                    .font(.syCaption)
                    .foregroundStyle(Color.syDim)
                    .lineLimit(1)
            } else {
                if !active.isEmpty || !fixable.isEmpty {
                    VStack(spacing: 0) {
                        if !fixable.isEmpty {
                            FixableNowRow(items: fixable, prefix: app.provider.numberPrefix, openList: { open(.mine) }, openItem: { app.open($0) }, fix: { app.openFix($0) })
                            if !active.isEmpty { OverviewDivider().padding(.leading, 12) }
                        }
                        ForEach(Array(active.enumerated()), id: \.element) { index, kind in
                            if index > 0 { OverviewDivider().padding(.leading, 12) }
                            NeedsYouRow(kind: kind, count: count(kind) ?? 0, peeks: peeks(kind), openList: { open(kind) }, openItem: { app.open($0) })
                        }
                    }
                    .overviewCard()
                }
                if !quiet.isEmpty {
                    let line = quiet.map(\.zeroPhrase).joined(separator: " · ")
                    Text(line.prefix(1).uppercased() + line.dropFirst())
                        .font(.syCaption)
                        .foregroundStyle(Color.syDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                moreLinks
            }
        }
    }

    private var moreLinks: some View {
        HStack(spacing: 14) {
            ForEach([OverviewTileKind.mine, .reviewed]) { kind in
                Button { open(kind) } label: {
                    HStack(spacing: 4) {
                        Text(count(kind).map(String.init) ?? "–")
                            .countTransition(count(kind) ?? 0)
                            .font(.syCaption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.syMuted)
                        Text(kind.label)
                            .font(.syCaption)
                            .foregroundStyle(Color.syMuted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .help(kind.title)
            }
        }
    }

    @ViewBuilder
    private var agentsCard: some View {
        let running = app.claude.tabs.filter(\.running).count
        let attention = app.claude.attentionCount
        HStack(spacing: 14) {
            Image(systemName: "terminal.fill")
                .font(.syIcon(16))
                .foregroundStyle(Color.syCoral)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.syText.opacity(0.06)))
            VStack(alignment: .leading, spacing: 2) {
                Text("Agents")
                    .font(.sy(size: 15, weight: .semibold))
                    .foregroundStyle(Color.syText)
                Text(agentsLine)
                    .font(.syCallout)
                    .foregroundStyle(attention > 0 ? Color.syCoralInk : Color.syMuted)
            }
            Spacer()
            if running > 0 { PYLoader(size: 14, label: "Agents working") }
            if Theme.usesGlass {
                Button(running + attention > 0 ? "Open Agents" : "New session") {
                    if running + attention > 0 { app.section = .claude } else { app.newAgentSession() }
                }
                .buttonStyle(GlassPrimaryButtonStyle(tint: .syAgentFill))
            } else {
                Button(running + attention > 0 ? "Open Agents" : "New session") {
                    if running + attention > 0 { app.section = .claude } else { app.newAgentSession() }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.syAgentFill)
                .controlSize(.regular)
            }
        }
        .padding(16)
        .modifier(AgentsCardSurface())
    }

    private var agentsLine: String {
        app.claude.statusLine ?? "Fix review comments and failing checks with an agent"
    }

    @ViewBuilder
    private var recentStrip: some View {
        let recent = Array(app.recentRoutes.compactMap { ShortLink.ref(route: $0) }.prefix(8))
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Label("Recently opened", systemImage: "clock.arrow.circlepath")
                    .font(.sySubheadline.weight(.medium))
                    .foregroundStyle(Color.syMuted)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(app.recentRoutes.prefix(8).enumerated()), id: \.offset) { _, route in
                            if let ref = ShortLink.ref(route: route) {
                                Button { app.open(route) } label: {
                                    Text(ShortLink.make(ref))
                                        .font(.syCallout.monospaced())
                                        .foregroundStyle(Color.syText)
                                        .modifier(RecentChip())
                                }
                                .buttonStyle(PressScale())
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct NeedsYouRow: View {
    let kind: OverviewTileKind
    let count: Int
    let peeks: [OverviewPeek]
    let openList: () -> Void
    let openItem: (Route) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: openList) {
                HStack(spacing: 10) {
                    Text("\(count)")
                        .font(.sy(size: 15, weight: .semibold).monospacedDigit())
                        .foregroundStyle(kind.countTint)
                        .frame(minWidth: TextZoom.shared.size(26), alignment: .trailing)
                        .countTransition(count)
                    Text(kind.label.prefix(1).uppercased() + kind.label.dropFirst())
                        .font(.syBody)
                        .foregroundStyle(Color.syText)
                        .lineLimit(1)
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PYPress())
            HStack(spacing: 6) {
                ForEach(Array(peeks.prefix(2).enumerated()), id: \.element) { index, peek in
                    if index > 0 { Text("·").foregroundStyle(Color.syDim) }
                    PeekLink(peek: peek) { if let route = peek.route { openItem(route) } }
                }
            }
            .font(.syCallout)
            .lineLimit(1)
            Spacer(minLength: 8)
            Button(action: openList) {
                Image(systemName: "chevron.right")
                    .font(.syIcon(10))
                    .foregroundStyle(Color.syDim)
                    .opacity(hovering ? 1 : 0.5)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PYPress())
            .accessibilityLabel("Open \(kind.title)")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: TextZoom.shared.size(36))
        .background { if hovering { OverviewRowHover() } }
        .contentShape(Rectangle())
        .onScrollSafeHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(kind.title), \(count)")
    }
}

private struct FixableNowRow: View {
    let items: [FixableItem]
    let prefix: String
    let openList: () -> Void
    let openItem: (Route) -> Void
    let fix: (FixableItem) -> Void
    @State private var hovering = false

    var body: some View {
        let first = items[0]
        HStack(spacing: 10) {
            Button(action: openList) {
                HStack(spacing: 10) {
                    Text("\(items.count)")
                        .font(.sy(size: 15, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.syText)
                        .frame(minWidth: TextZoom.shared.size(26), alignment: .trailing)
                        .countTransition(items.count)
                    Text("Fixable now")
                        .font(.syBody)
                        .foregroundStyle(Color.syText)
                        .lineLimit(1)
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PYPress())
            HStack(spacing: 6) {
                FixablePeek(text: "\(prefix)\(first.item.number) · \(first.reason)", help: "\(first.item.repository.nameWithOwner)\(prefix)\(first.item.number) · \(first.item.title)") { openItem(first.item.route) }
                if items.count > 1 {
                    Text("· \(items.count - 1) more").foregroundStyle(Color.syDim).fixedSize()
                }
            }
            .font(.syCallout)
            .lineLimit(1)
            Spacer(minLength: 8)
            FixNowButton { fix(first) }
                .help("Open \(prefix)\(first.item.number) and start an agent session for it")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: TextZoom.shared.size(36))
        .background { if hovering { OverviewRowHover() } }
        .contentShape(Rectangle())
        .onScrollSafeHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Fixable now, \(items.count)")
    }
}

private struct FixablePeek: View {
    let text: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .foregroundStyle(hovering ? Color.syLink : Color.syMuted)
                .underline(hovering)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hovering = $0 }
        .help(help)
    }
}

struct WeeklyRecapLine: View {
    var body: some View {
        if let line = Harbor.shared.weekRecap.line {
            HStack(spacing: 10) {
                Image(systemName: "calendar")
                    .font(.syIcon(12))
                    .foregroundStyle(Color.syDim)
                Text(line)
                    .font(.syCallout)
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .overviewCard()
            .help("Counted on this Mac from what PullYard saw: reviews you submitted, agent fixes that went green, and your pull requests that merged. Nothing leaves the Mac.")
            .accessibilityElement(children: .combine)
        }
    }
}

private struct PeekLink: View {
    let peek: OverviewPeek
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(peek.title)
                .foregroundStyle(hovering ? Color.syLink : Color.syMuted)
                .underline(hovering)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hovering = $0 }
        .help("\(peek.repo)#\(peek.number) · \(peek.title)")
    }
}

private struct OverviewRow: View {
    let item: SearchItem
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Avatar(url: item.author?.avatarUrl, size: 26, ring: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.syBody.weight(.medium))
                        .foregroundStyle(Color.syText)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text("\(item.repository.nameWithOwner)#\(item.number)").font(.syCaption.monospaced())
                        Text("·")
                        Text(item.author?.login ?? "")
                        Text("·")
                        Text(Fmt.rel(item.updatedAt))
                    }
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                CIChip(state: item.ciState)
                if let a = item.additions, let d = item.deletions { DiffStat(additions: a, deletions: d) }
                Image(systemName: "chevron.right").font(.syIcon(10)).foregroundStyle(Color.syDim)
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .hoverHighlight(radius: 8)
        .help(item.title)
    }
}

struct CalmWatersHero: View {
    let cleared: Int
    let serial: Int
    var calm = false
    @AppStorage("harbor.clearSeen") private var seen = 0

    var body: some View {
        HStack(spacing: 10) {
            ShipLineDrawOn(size: 26, play: serial > seen)
                .id(serial)
            Text(cleared > 0 ? "You cleared \(plural(cleared, "review", "reviews")) today" : calm ? "Calm waters. Nothing needs you right now." : "No reviews wait for you")
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
                .contentTransition(Motion.reduced ? .identity : .numericText())
                .animation(Motion.count, value: cleared)
        }
        .padding(.vertical, 2)
        .task(id: serial) {
            guard serial > seen else { return }
            try? await Task.sleep(for: .seconds(Motion.Dur.story))
            seen = serial
        }
    }
}

struct SinceAwayLine: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let harbor = Harbor.shared
        let fragments = Array(harbor.fragments(prefix: app.provider.numberPrefix).prefix(5))
        if let since = harbor.awaySince, !fragments.isEmpty {
            HStack(spacing: 5) {
                Text("Since \(since.formatted(date: .omitted, time: .shortened))")
                    .foregroundStyle(Color.syMuted)
                ForEach(fragments) { fragment in
                    Text("·").foregroundStyle(Color.syDim)
                    if let ref = fragment.ref {
                        SinceAwayLink(text: fragment.text) { app.open(.pr(ref)) }
                    } else {
                        SinceAwayLink(text: fragment.text) { app.section = .prs(.reviewRequested) }
                    }
                }
            }
            .font(.syCallout)
            .lineLimit(1)
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Since \(since.formatted(date: .omitted, time: .shortened))")
        }
    }
}

private struct SinceAwayLink: View {
    let text: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .foregroundStyle(hovering ? Color.syLink : Color.syText)
                .underline(hovering)
        }
        .buttonStyle(PYPress(radius: 4))
        .onScrollSafeHover { hovering = $0 }
    }
}

// MARK: Glass

/// A card on the Overview page. Glass: black@.20 (dark) / text@.04 (light), radius 14, 0.5pt
/// white@.08 / black@.08 ring, sitting on the shell's content layer. Otherwise the old raised card.
private struct OverviewCard: ViewModifier {
    func body(content: Content) -> some View {
        if Theme.usesGlass {
            content
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .glassCardStyle(radius: 14)
        } else {
            content
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.syRaised)
                }
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.syLine))
        }
    }
}

extension View {
    fileprivate func overviewCard() -> some View { modifier(OverviewCard()) }
}

/// The agents card: the glass card under glass, `pyCardSurface` otherwise (unchanged).
private struct AgentsCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        if Theme.usesGlass { content.overviewCard() } else { content.pyCardSurface(radius: 12) }
    }
}

/// Hairline between rows inside an Overview card: softer under glass.
private struct OverviewDivider: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Rectangle()
            .fill(Theme.usesGlass ? (scheme == .dark ? Color.white : Color.black).opacity(0.06) : Color.syLine)
            .frame(height: Theme.usesGlass ? 0.5 : 1)
    }
}

/// Hover fill of a row inside an Overview card.
private struct OverviewRowHover: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if Theme.usesGlass { GlassChrome.hoverFill(dark: scheme == .dark) } else { Color.syHover }
    }
}

/// The "Fixable now" row's Fix button: the shared primary button with a coral fill under glass,
/// the old small bordered coral button otherwise.
private struct FixNowButton: View {
    let action: () -> Void

    var body: some View {
        if Theme.usesGlass {
            Button("Fix", action: action)
                .buttonStyle(GlassPrimaryButtonStyle(tint: .syCoralFill))
        } else {
            Button("Fix", action: action)
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(Color.syCoral)
        }
    }
}

/// A "Recently opened" chip: the design's raised capsule pill under glass.
private struct RecentChip: ViewModifier {
    func body(content: Content) -> some View {
        if Theme.usesGlass {
            content.glassPill(height: 28, horizontal: 12)
        } else {
            content
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.syRaised))
                .overlay(Capsule().strokeBorder(Color.syLine))
        }
    }
}
