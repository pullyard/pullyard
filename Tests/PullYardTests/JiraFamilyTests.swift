import XCTest
@testable import PullYard

final class JiraFamilyTests: XCTestCase {
    private let base = URL(string: "https://x.atlassian.net")!

    private func raw(_ key: String, _ category: String, type: String = "Task", parent: [String: Any]? = nil, subtasks: [[String: Any]]? = nil) -> [String: Any] {
        var fields: [String: Any] = [
            "summary": "s \(key)",
            "status": ["name": category, "id": "1", "statusCategory": ["key": category]],
            "issuetype": ["name": type]
        ]
        if let parent { fields["parent"] = parent }
        if let subtasks { fields["subtasks"] = subtasks }
        return ["key": key, "fields": fields]
    }

    func testParsesParentTypeAndSubtasks() {
        let story = ["key": "A-1", "fields": ["summary": "Login story", "issuetype": ["name": "Story"]]] as [String: Any]
        let o = raw("A-2", "new", parent: story, subtasks: [raw("A-3", "done", type: "Sub-task"), raw("A-4", "new", type: "Sub-task")])
        let issue = JiraClient.parseIssue(o, base: base)
        XCTAssertEqual(issue.parentKey, "A-1")
        XCTAssertEqual(issue.parentSummary, "Login story")
        XCTAssertEqual(issue.parentType, "Story")
        XCTAssertEqual(issue.subtasks?.map(\.key), ["A-3", "A-4"])
        XCTAssertEqual(issue.subtasks?.first?.statusCategory, "done")
    }

    func testChildProgressCombinesSubtasksAndBoardChildren() {
        let story = JiraClient.parseIssue(raw("A-1", "indeterminate", type: "Story", subtasks: [raw("A-5", "done", type: "Sub-task")]), base: base)
        let done = JiraClient.parseIssue(raw("A-2", "done", parent: ["key": "A-1"]), base: base)
        let open = JiraClient.parseIssue(raw("A-3", "new", parent: ["key": "A-1"]), base: base)
        let subOnBoard = JiraClient.parseIssue(raw("A-5", "done", type: "Sub-task", parent: ["key": "A-1"]), base: base)
        let progress = JiraChildProgress.map([story, done, open, subOnBoard])
        XCTAssertEqual(progress["A-1"], JiraChildProgress(done: 2, total: 3))
        XCTAssertNil(progress["A-2"])
    }

    func testParsesIssueLinksInBothDirections() {
        var o = raw("A-100", "new")
        var fields = o["fields"] as! [String: Any]
        let type: [String: Any] = ["name": "Blocks", "inward": "is blocked by", "outward": "blocks"]
        fields["issuelinks"] = [
            ["type": type, "outwardIssue": raw("A-101", "done")],
            ["type": type, "inwardIssue": raw("A-102", "new")],
            ["type": type]
        ]
        o["fields"] = fields
        let links = JiraClient.parseIssue(o, base: base).links
        XCTAssertEqual(links?.map(\.relation), ["blocks", "is blocked by"])
        XCTAssertEqual(links?.map(\.issue.key), ["A-101", "A-102"])
        XCTAssertEqual(links?.first?.issue.url, "https://x.atlassian.net/browse/A-101")
    }
}
