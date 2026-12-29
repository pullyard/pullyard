import Foundation

struct JiraBoardMove: Identifiable {
    struct Status: Equatable {
        let name: String
        let category: String
        let id: String?
    }

    let id = UUID()
    let key: String
    let before: String?
    let after: String?
    var status: Status?
    let home: Set<String>
    var confirmed: Int?
    private(set) var origin: JiraIssue?
    private(set) var preceding: [String] = []
    private(set) var following: [String] = []

    init(key: String, before: String?, after: String?, status: Status?, home: Set<String>) {
        self.key = key
        self.before = before
        self.after = after
        self.status = status
        self.home = home
    }

    mutating func apply(to issues: [JiraIssue]) -> [JiraIssue] {
        guard let from = issues.firstIndex(where: { $0.key == key }) else { return issues }
        origin = issues[from]
        preceding = issues[..<from].reversed().map(\.key)
        following = issues[(from + 1)...].map(\.key)
        var out = issues
        var moved = out.remove(at: from)
        if let status { moved = moved.copy(status: status, updated: Date()) }
        if let before, let to = out.firstIndex(where: { $0.key == before }) {
            out.insert(moved, at: to)
        } else if let after, let to = out.firstIndex(where: { $0.key == after }) {
            out.insert(moved, at: to + 1)
        } else {
            out.append(moved)
        }
        return out
    }

    func undo(in issues: [JiraIssue]) -> [JiraIssue] {
        guard let origin, let from = issues.firstIndex(where: { $0.key == key }) else { return issues }
        var out = issues
        var card = out.remove(at: from)
        if status != nil {
            card = card.copy(status: Status(name: origin.status, category: origin.statusCategory, id: origin.statusID), updated: origin.updated)
        }
        let neighbours = Set(out.filter { home.isEmpty || $0.statusID.map(home.contains) == true }.map(\.key))
        if let key = preceding.first(where: neighbours.contains), let to = out.firstIndex(where: { $0.key == key }) {
            out.insert(card, at: to + 1)
        } else if let key = following.first(where: neighbours.contains), let to = out.firstIndex(where: { $0.key == key }) {
            out.insert(card, at: to)
        } else {
            out.insert(card, at: min(from, out.count))
        }
        return out
    }

    static func changesNothing(_ key: String, before: String?, column: [String]) -> Bool {
        guard let i = column.firstIndex(of: key) else { return false }
        guard let before else { return i == column.count - 1 }
        return before == key || i + 1 < column.count && column[i + 1] == before
    }
}

extension JiraIssue {
    func copy(status new: JiraBoardMove.Status? = nil, description text: String? = nil, updated date: Date?) -> JiraIssue {
        JiraIssue(key: key, summary: summary, status: new?.name ?? status, statusCategory: new?.category ?? statusCategory,
                  type: type, priority: priority, assignee: assignee, assigneeAvatar: assigneeAvatar, reporter: reporter,
                  description: text ?? description, url: url, updated: date, parentKey: parentKey, parentSummary: parentSummary,
                  attachments: attachments, connectionID: connectionID, statusID: new.map(\.id) ?? statusID, labels: labels,
                  created: created, reporterAvatar: reporterAvatar, parentType: parentType, subtasks: subtasks, links: links)
    }
}
