import SwiftUI

struct JiraParentLink: View {
    let key: String
    let summary: String?
    let type: String?
    let inApp: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.left.up").font(.syCaption2.weight(.semibold))
                    .foregroundStyle(Color.syDim)
                Image(systemName: JiraStyle.typeIcon(type)).font(.syCaption2)
                    .foregroundStyle(JiraStyle.typeColor(type))
                Text(key).font(.syCaption.weight(.semibold).monospaced())
                    .foregroundStyle(hover ? Color.syText : Color.syMuted)
                if let summary {
                    Text(summary).font(.syCaption).lineLimit(1)
                        .foregroundStyle(hover ? Color.syText : Color.syMuted)
                }
                Image(systemName: inApp ? "chevron.right" : "arrow.up.right").font(.syCaption2.weight(.semibold))
                    .foregroundStyle(Color.syDim)
                    .opacity(hover ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.syText.opacity(hover ? 0.07 : 0.04)))
            .contentShape(Capsule())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hover = $0 }
        .help(inApp ? "Open the parent \(type?.lowercased() ?? "work item")" : "Parent work item. Opens in Jira.")
        .accessibilityLabel("Parent \(key)\(summary.map { ", \($0)" } ?? "")")
    }
}

struct JiraChildrenSection: View {
    let children: [JiraIssue]
    let onOpen: (JiraIssue) -> Void

    private var done: Int { children.filter { $0.statusCategory == "done" }.count }

    private var title: String {
        children.allSatisfy { ($0.type ?? "").lowercased().contains("sub") } ? "Subtasks" : "Child work items"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(title).font(.sySubheadline.weight(.medium)).foregroundStyle(Color.syDim)
                Text("\(done) of \(children.count) done").font(.syCaption).foregroundStyle(Color.syMuted)
                Spacer(minLength: 8)
                progress.frame(width: 120)
            }
            VStack(spacing: 2) {
                ForEach(children) { child in
                    JiraChildRow(issue: child) { onOpen(child) }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.sySunken))
    }

    private var progress: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.syText.opacity(0.08))
                Capsule().fill(Color.syGreen)
                    .frame(width: children.isEmpty ? 0 : geo.size.width * CGFloat(done) / CGFloat(children.count))
            }
        }
        .frame(height: 5)
        .accessibilityLabel("\(done) of \(children.count) done")
    }
}

struct JiraLinksSection: View {
    let links: [JiraIssueLink]
    let onOpen: (JiraIssue) -> Void

    private var groups: [(relation: String, issues: [JiraIssue])] {
        var order: [String] = []
        var byRelation: [String: [JiraIssue]] = [:]
        for link in links {
            if byRelation[link.relation] == nil { order.append(link.relation) }
            byRelation[link.relation, default: []].append(link.issue)
        }
        return order.map { ($0, byRelation[$0] ?? []) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Linked work items").font(.sySubheadline.weight(.medium)).foregroundStyle(Color.syDim)
                Text("\(links.count)").font(.syCaption).foregroundStyle(Color.syMuted)
            }
            ForEach(groups, id: \.relation) { group in
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.relation.prefix(1).uppercased() + group.relation.dropFirst())
                        .font(.syCaption.weight(.medium)).foregroundStyle(Color.syMuted)
                        .padding(.horizontal, 8)
                        .padding(.top, 2)
                    ForEach(group.issues) { linked in
                        JiraChildRow(issue: linked) { onOpen(linked) }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.sySunken))
    }
}

private struct JiraChildRow: View {
    let issue: JiraIssue
    let onOpen: () -> Void
    @State private var hover = false

    private var done: Bool { issue.statusCategory == "done" }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 9) {
                Image(systemName: JiraStyle.typeIcon(issue.type)).font(.syCaption)
                    .foregroundStyle(JiraStyle.typeColor(issue.type))
                    .frame(width: 16)
                Text(issue.key).font(.syCaption.weight(.semibold).monospaced())
                    .foregroundStyle(done ? Color.syDim : Color.syMuted)
                    .strikethrough(done)
                Text(issue.summary).font(.syCallout)
                    .foregroundStyle(done ? Color.syMuted : Color.syText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if issue.assignee != nil {
                    Avatar(url: issue.assigneeAvatar, size: 18).help(issue.assignee ?? "")
                }
                JiraStatusPill(status: issue.status, category: issue.statusCategory)
                Image(systemName: "chevron.right").font(.syCaption2.weight(.semibold))
                    .foregroundStyle(Color.syDim)
                    .opacity(hover ? 1 : 0.4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.syText.opacity(hover ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hover = $0 }
        .help("Open \(issue.key)")
        .contextMenu {
            Button("Open in Jira") { openInBrowser(issue.url) }
            Button("Copy Key") { copyToPasteboard(issue.key) }
        }
        .accessibilityLabel("\(issue.key), \(issue.summary), \(issue.status)")
    }
}

struct JiraChildProgress: Equatable {
    var done = 0
    var total = 0

    static func map(_ issues: [JiraIssue]) -> [String: JiraChildProgress] {
        var categories: [String: [String: String]] = [:]
        for issue in issues {
            for sub in issue.subtasks ?? [] { categories[issue.key, default: [:]][sub.key] = sub.statusCategory }
            if let parent = issue.parentKey { categories[parent, default: [:]][issue.key] = issue.statusCategory }
        }
        return categories.mapValues { kids in
            JiraChildProgress(done: kids.values.filter { $0 == "done" }.count, total: kids.count)
        }
    }
}
