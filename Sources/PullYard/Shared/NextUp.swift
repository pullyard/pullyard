import SwiftUI
import UserNotifications

struct NextUpPanel: View {
    @Environment(AppModel.self) private var app

    private var reviews: [SearchItem] { Array(app.reviewRequests.prefix(3)) }

    private var ready: [SearchItem] { Array(app.myPRSummary.ready.prefix(3)) }

    private var attention: [SearchItem] {
        Array(app.myPRs.filter { item in
            ["FAILURE", "ERROR"].contains(item.ciState ?? "") || item.reviewDecision == "CHANGES_REQUESTED"
        }.prefix(3))
    }

    private var recent: [ItemRef] {
        var seen = Set<ItemRef>()
        let shown = Set((ready + reviews + attention).map(\.ref))
        return app.recentRoutes.compactMap { ShortLink.ref(route: $0) }.filter { !shown.contains($0) && seen.insert($0).inserted }.prefix(3).map { $0 }
    }

    var body: some View {
        let ready = ready, reviews = reviews, attention = attention, recent = recent
        if !ready.isEmpty || !reviews.isEmpty || !attention.isEmpty || !recent.isEmpty {
            HStack(alignment: .top, spacing: 12) {
                if !ready.isEmpty {
                    card("Ready to merge", icon: "arrow.triangle.merge", tint: .syGreen) {
                        ForEach(ready) { item in itemRow(item) }
                    }
                }
                if !reviews.isEmpty {
                    card("Review requests", icon: "eye.fill", tint: .sySky) {
                        ForEach(reviews) { item in itemRow(item) }
                    }
                }
                if !attention.isEmpty {
                    card("Needs attention", icon: "exclamationmark.triangle.fill", tint: .syAmberInk) {
                        ForEach(attention) { item in itemRow(item) }
                    }
                }
                if !recent.isEmpty {
                    card("Recent", icon: "clock.arrow.circlepath", tint: .syMuted) {
                        ForEach(recent, id: \.self) { ref in
                            Button { app.open(.pr(ref)) } label: {
                                Text(ShortLink.make(ref))
                                    .font(.syCallout.monospaced())
                                    .foregroundStyle(Color.syText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PYPress())
                            .hoverHighlight(radius: 6)
                        }
                    }
                }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 24)
        }
    }

    private func card<Content: View>(_ title: String, icon: String, tint: Color, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.sy(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            content()
        }
        .padding(12)
        .frame(maxWidth: 240, alignment: .topLeading)
        .modifier(NextUpCard())
    }

    private func itemRow(_ item: SearchItem) -> some View {
        Button { app.open(item.route) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: item.visualState.compactIcon)
                    .font(.syIcon(9))
                    .foregroundStyle(item.visualState.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.syCallout)
                        .foregroundStyle(Color.syText)
                        .lineLimit(2)
                    Text("\(item.repository.nameWithOwner)#\(item.number)")
                        .font(.syCaption.monospaced())
                        .foregroundStyle(Color.syMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .hoverHighlight(radius: 6)
        .help(item.title)
    }
}

struct FirstRunChecklist: View {
    static let completeKey = "onboarding.checklistComplete"
    /// Glass only: span the column like the other Overview cards instead of the fixed 420pt.
    var fullWidth = false
    @Environment(AppModel.self) private var app
    @AppStorage("onboarding.checklistDismissed") private var dismissed = false
    @AppStorage(FirstRunChecklist.completeKey) private var complete = false
    @AppStorage(FirstRunProgress.reviewedKey) private var reviewed = false
    @AppStorage(FirstRunProgress.agentFixKey) private var agentFix = false
    @Environment(\.openSettings) private var openSettings
    @State private var agents = ClaudeAccountStore.shared
    @State private var jira = JiraConnections.shared
    @State private var login = LaunchAtLogin.shared
    @State private var celebrating = false

    private var allDone: Bool { reviewed && agentFix && login.enabled }

    var body: some View {
        if !dismissed, !complete {
            Group {
                if allDone || celebrating {
                    doneCard
                } else {
                    checklist
                }
            }
            .padding(14)
            .modifier(ChecklistCard(fullWidth: fullWidth))
            .onAppear { login.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login.refresh() }
            .task(id: allDone) {
                guard allDone else { return }
                celebrating = true
                try? await Task.sleep(for: .seconds(2.4))
                withAnimation(Motion.settle) { complete = true }
            }
            .task { if !agents.isLoggedIn { await agents.refresh() } }
        }
    }

    private var doneCard: some View {
        HStack(spacing: 10) {
            DrawOnCheck(size: 16, color: .syGreen, play: !Motion.reduced)
            VStack(alignment: .leading, spacing: 1) {
                Text("You’re set up").font(.syCallout.weight(.medium)).foregroundStyle(Color.syText)
                Text("This checklist won’t come back.").font(.syCaption).foregroundStyle(Color.syMuted)
            }
            Spacer(minLength: 0)
        }
        .transition(.opacity)
    }

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Get set up")
                    .font(.sy(size: Theme.usesGlass ? 12 : 10, weight: .semibold))
                    .foregroundStyle(Theme.usesGlass ? Color.syDim : Color.syMuted)
                Spacer()
                Button { dismissed = true } label: { Image(systemName: "xmark").font(.syIcon(9)) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.syMuted)
                    .help("Hide this checklist for good")
                    .accessibilityLabel("Hide checklist")
            }
            step("Signed in", done: true, detail: (app.user?.login).map { "@\($0) on \(app.provider.title)" } ?? app.provider.title) {}
            step("Review or merge a \(app.provider.requestTitle)", done: reviewed, detail: "Approve, comment or merge without opening the browser", actionTitle: app.reviewRequests.isEmpty ? nil : "Start") {
                app.section = .prs(.reviewRequested)
            }
            agentStep
            step("Open PullYard at login", done: login.enabled, detail: login.needsApproval ? "Waiting for your OK in Login Items" : "Review requests and agent results reach you without opening it", actionTitle: login.needsApproval ? "Open Login Items" : "Turn on") {
                if login.needsApproval { login.openLoginItems() } else { login.set(true) }
            }
            if !jira.isConfigured {
                Rectangle().fill(Color.syLine).frame(height: 1).padding(.vertical, 2)
                HStack(spacing: 10) {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(Color.syDim)
                        .font(.syIcon(13, weight: .regular))
                    Text("Optional: link Jira to see work items next to the \(app.provider.requestTitle)")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                    Spacer(minLength: 8)
                    Button("Link") {
                        UserDefaults.standard.set("integrations", forKey: "settings.tab")
                        openSettings()
                    }
                    .buttonStyle(.link)
                    .font(.syCaption)
                }
            }
        }
    }

    @ViewBuilder
    private var agentStep: some View {
        let fixable = app.fixableNow.first
        if !agents.isLoggedIn {
            step("Fix a comment with an agent", done: agentFix, detail: "Runs Claude Code on this Mac. You approve each step.", actionTitle: "Set up") {
                UserDefaults.standard.set("agents", forKey: "settings.tab")
                openSettings()
            }
        } else if let fixable {
            step("Fix a comment with an agent", done: agentFix, detail: "\(app.provider.numberPrefix)\(fixable.item.number) has \(fixable.reason)", actionTitle: "Fix") {
                app.openFix(fixable)
            }
        } else {
            step("Fix a comment with an agent", done: agentFix, detail: "When a \(app.provider.requestTitle) of yours gets comments, press Fix", actionTitle: nil) {}
        }
    }

    private func step(_ title: String, done: Bool, detail: String, actionTitle: String? = "Set up", action: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.syGreen : Color.syDim)
                .font(.syIcon(13, weight: .regular))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.syCallout.weight(.medium)).foregroundStyle(done ? Color.syMuted : Color.syText)
                Text(detail).font(.syCaption).foregroundStyle(Color.syMuted)
            }
            Spacer(minLength: 8)
            if !done, let actionTitle {
                if Theme.usesGlass {
                    Button(actionTitle, action: action).buttonStyle(GlassPillButtonStyle())
                } else {
                    Button(actionTitle, action: action).controlSize(.small)
                }
            }
        }
    }
}

/// The checklist's card: the shared glass card (column width when `fullWidth`) under glass,
/// the old fixed-width raised card otherwise (unchanged).
private struct ChecklistCard: ViewModifier {
    let fullWidth: Bool

    func body(content: Content) -> some View {
        if Theme.usesGlass {
            content
                .frame(maxWidth: fullWidth ? .infinity : 420, alignment: .leading)
                .glassCardStyle(radius: 14)
        } else {
            content
                .frame(width: 420, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.card).fill(Color.syRaised))
                .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Color.syLine))
        }
    }
}

/// A Next Up card: the shared glass card under glass, the old raised card otherwise.
private struct NextUpCard: ViewModifier {
    func body(content: Content) -> some View {
        if Theme.usesGlass {
            content.glassCardStyle(radius: 13)
        } else {
            content
                .background(RoundedRectangle(cornerRadius: Radius.card).fill(Color.syRaised))
                .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Color.syLine))
        }
    }
}
