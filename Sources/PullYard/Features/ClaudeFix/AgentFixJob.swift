import Foundation

enum AgentFixJob: Equatable {
    case comments(Int)
    case checks(Int)
    case conflicts

    static func pick(unresolved: Int, failing: Int, conflicts: Bool) -> AgentFixJob? {
        if unresolved > 0 { return .comments(unresolved) }
        if failing > 0 { return .checks(failing) }
        if conflicts { return .conflicts }
        return nil
    }

    var title: String {
        switch self {
        case .comments(let n): return "Fix " + plural(n, "comment", "comments")
        case .checks(let n): return n == 1 ? "Fix failing check" : "Fix \(n) failing checks"
        case .conflicts: return "Resolve conflicts"
        }
    }

    var help: String {
        switch self {
        case .comments: return "Start an agent session for the unresolved review comments. The menu also has failing checks and conflicts."
        case .checks: return "Start an agent session for the failing checks. The menu also has review comments and conflicts."
        case .conflicts: return "Start an agent session that resolves the merge conflicts. The menu also has review comments and failing checks."
        }
    }
}

struct FixableItem: Identifiable, Equatable {
    let item: SearchItem
    let comments: Int
    let failing: Bool

    var id: String { item.id }

    var reason: String {
        var parts: [String] = []
        if comments > 0 { parts.append(plural(comments, "unresolved comment", "unresolved comments")) }
        if failing { parts.append("failing checks") }
        return parts.joined(separator: " · ")
    }

    static func == (a: FixableItem, b: FixableItem) -> Bool {
        a.id == b.id && a.comments == b.comments && a.failing == b.failing
    }

    static func list(_ items: [SearchItem]) -> [FixableItem] {
        items.compactMap { item in
            guard item.isPR, item.prState ?? "OPEN" == "OPEN" else { return nil }
            let comments = item.unresolvedThreadCount ?? 0
            let failing = ["FAILURE", "ERROR"].contains(item.ciState ?? "")
            guard comments > 0 || failing else { return nil }
            return FixableItem(item: item, comments: comments, failing: failing)
        }
    }
}

enum StandupStatus {
    enum Group: Int, CaseIterable {
        case failing, changesRequested, ready, waiting, draft

        var title: String {
            switch self {
            case .failing: return "Failing checks"
            case .changesRequested: return "Changes requested"
            case .ready: return "Ready to merge"
            case .waiting: return "Waiting for review"
            case .draft: return "Draft"
            }
        }
    }

    static func group(_ item: SearchItem) -> Group {
        if ["FAILURE", "ERROR"].contains(item.ciState ?? "") { return .failing }
        if item.reviewDecision == "CHANGES_REQUESTED" { return .changesRequested }
        if item.isDraft == true { return .draft }
        if item.reviewDecision == "APPROVED", item.ciState == "SUCCESS" || item.ciState == nil, item.mergeable != "CONFLICTING" { return .ready }
        return .waiting
    }

    static func markdown(_ items: [SearchItem], prefix: String, title: String, date: Date = Date()) -> String {
        let open = items.filter { $0.isPR }
        var lines = ["**\(title) · \(date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))**"]
        if open.isEmpty {
            lines.append("")
            lines.append("No open \(title.lowercased()).")
            return lines.joined(separator: "\n")
        }
        let grouped = Dictionary(grouping: open, by: group)
        for g in Group.allCases {
            guard let members = grouped[g], !members.isEmpty else { continue }
            lines.append("")
            lines.append("\(g.title) (\(members.count))")
            for item in members {
                let clean = item.title.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
                lines.append("- [\(item.repo.name)\(prefix)\(item.number)](\(item.url)) \(clean)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
