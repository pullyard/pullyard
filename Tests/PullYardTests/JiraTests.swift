import XCTest
@testable import PullYard

final class JiraTests: XCTestCase {
    func testExtractsKeysAndSkipsNoise() {
        XCTAssertEqual(JiraKeys.extract(["PAY-142: retry webhooks (see PAY-7)", "uses UTF-8 and SHA-256"]), ["PAY-142", "PAY-7"])
        XCTAssertEqual(JiraKeys.extract(branch: "feature/pay-142-retry"), ["PAY-142"])
        XCTAssertEqual(JiraKeys.extract(["xPAY-12", "PAY-0"]), [])
    }

    func testParsesIssue() {
        let o: [String: Any] = [
            "key": "PAY-142",
            "fields": [
                "summary": "Retry webhooks",
                "status": ["name": "In Progress", "statusCategory": ["key": "indeterminate"]],
                "issuetype": ["name": "Bug"],
                "assignee": ["displayName": "Sam Lee"],
                "updated": "2026-10-20T09:15:00.000+0200",
            ],
            "renderedFields": ["description": "<p>Webhooks fail &amp; never retry.</p><ul><li>Add backoff</li></ul>"],
        ]
        let issue = JiraClient.parseIssue(o, base: URL(string: "https://acme.atlassian.net")!)
        XCTAssertEqual(issue.status, "In Progress")
        XCTAssertEqual(issue.statusCategory, "indeterminate")
        XCTAssertEqual(issue.url, "https://acme.atlassian.net/browse/PAY-142")
        XCTAssertEqual(issue.description, "Webhooks fail & never retry.\n\n• Add backoff")
        XCTAssertNotNil(issue.updated)
    }

    func testParsesAttachmentsAndKinds() {
        let o: [String: Any] = [
            "key": "KRIS-716",
            "fields": [
                "summary": "Dialog stays",
                "attachment": [
                    ["id": "10001", "filename": "ScreenRecording_1.MP4", "mimeType": "video/mp4", "size": 4_200_000,
                     "content": "https://acme.atlassian.net/rest/api/2/attachment/content/10001",
                     "author": ["displayName": "Alexan"], "created": "2026-11-17T15:59:46.000+0400"],
                    ["id": 10002, "filename": "shot.PNG", "mimeType": "application/octet-stream", "size": 1200,
                     "content": "https://acme.atlassian.net/rest/api/2/attachment/content/10002",
                     "thumbnail": "https://acme.atlassian.net/rest/api/2/attachment/thumbnail/10002"],
                    ["id": "10003", "filename": "log.txt", "mimeType": "text/plain", "size": 10,
                     "content": "https://acme.atlassian.net/rest/api/2/attachment/content/10003"],
                    ["id": "10004", "filename": "broken.png"],
                ],
            ],
        ]
        let issue = JiraClient.parseIssue(o, base: URL(string: "https://acme.atlassian.net")!)
        XCTAssertEqual(issue.attachments.map(\.id), ["10001", "10002", "10003"])
        XCTAssertEqual(issue.attachments.map(\.kind), [.video, .image, .other])
        XCTAssertEqual(issue.attachments[0].author, "Alexan")
        XCTAssertNotNil(issue.attachments[0].created)
        XCTAssertNotNil(issue.attachments[1].thumbnail)
        XCTAssertFalse(issue.attachments[2].isMedia)
    }

    func testAuthorizationHeader() {
        XCTAssertEqual(JiraConnections.authorization(email: "", token: "abc"), "Bearer abc")
        XCTAssertEqual(JiraConnections.authorization(email: "a@b.c", token: "t"), "Basic " + Data("a@b.c:t".utf8).base64EncodedString())
    }

    func testRoutesByOverrideThenProjectKeyThenLearned() {
        let a = JiraConnection(id: "a", name: "Work A", site: "a.atlassian.net", email: "", projectKeys: ["COM", "PAY"])
        let b = JiraConnection(id: "b", name: "Work B", site: "b.atlassian.net", email: "", projectKeys: ["OPS", "PAY"])
        let both = [a, b]
        let repo = RepoRef(owner: "Mabrook", name: "App")
        func route(_ key: String, repo: RepoRef? = nil, org: [String: String] = [:], repos: [String: String] = [:], learned: [String: String] = [:], in list: [JiraConnection] = both) -> String? {
            JiraConnections.route(issueKey: key, repo: repo, connections: list, orgOverrides: org, repoOverrides: repos, learned: learned)?.id
        }
        XCTAssertEqual(route("COM-1"), "a")
        XCTAssertEqual(route("OPS-12"), "b")
        XCTAssertNil(route("PAY-3"))
        XCTAssertEqual(route("PAY-3", learned: ["PAY": "b"]), "b")
        XCTAssertNil(route("NEW-1"))
        XCTAssertEqual(route("NEW-1", learned: ["NEW": "a"]), "a")
        XCTAssertEqual(route("OPS-1", repo: repo, org: ["mabrook": "a"]), "a")
        XCTAssertEqual(route("OPS-1", repo: repo, org: ["mabrook": "a"], repos: ["mabrook/app": "b"]), "b")
        XCTAssertEqual(route("OPS-1", repo: repo, org: ["mabrook": "gone"]), "b")
        XCTAssertEqual(route("XYZ-9", in: [a]), "a")
        XCTAssertEqual(JiraConnections.projectKey(of: "com-12"), "COM")
    }

    func testWorkItemLinksResolveToSiteAndKey() {
        let connections = [
            JiraConnection(id: "a", name: "Acme", site: "https://acme.atlassian.net", email: ""),
            JiraConnection(id: "b", name: "Self-hosted", site: "https://tools.example.com/jira", email: "")
        ]
        func link(_ s: String) -> String? {
            JiraLinks.target(of: URL(string: s)!, connections: connections).map { $0.site + " " + $0.key }
        }
        XCTAssertEqual(link("https://acme.atlassian.net/browse/KRIS-792"), "https://acme.atlassian.net KRIS-792")
        XCTAssertEqual(link("https://acme.atlassian.net/browse/KRIS-792?focusedCommentId=1"), "https://acme.atlassian.net KRIS-792")
        XCTAssertEqual(link("https://acme.atlassian.net/jira/software/c/projects/KRIS/boards/1?selectedIssue=KRIS-7"), "https://acme.atlassian.net KRIS-7")
        XCTAssertEqual(link("https://acme.atlassian.net/jira/software/projects/KRIS/issues/KRIS-8"), "https://acme.atlassian.net KRIS-8")
        XCTAssertEqual(link("https://tools.example.com/jira/browse/OPS-1"), "https://tools.example.com/jira OPS-1")
        XCTAssertEqual(link("https://other.atlassian.net/browse/X1-2"), "https://other.atlassian.net X1-2")
        XCTAssertNil(link("https://acme.atlassian.net/browse/KRIS"))
        XCTAssertNil(link("https://acme.atlassian.net/wiki/spaces/A/pages/1"))
        XCTAssertNil(link("https://tools.example.com/other/browse/OPS-1"))
        XCTAssertNil(link("https://github.com/browse/OPS-1"))
        XCTAssertNil(link("mailto:a@acme.atlassian.net"))
    }

    func testLinkTriesEveryAccountOnItsSite() {
        let connections = [
            JiraConnection(id: "a", name: "A", site: "https://acme.atlassian.net", email: "1"),
            JiraConnection(id: "b", name: "B", site: "https://beta.atlassian.net", email: "1"),
            JiraConnection(id: "c", name: "C", site: "https://acme.atlassian.net", email: "2")
        ]
        let known = JiraLinks.placeholder(site: "https://acme.atlassian.net", key: "K-1")
        XCTAssertEqual(JiraLinks.connections(for: known, preferred: "c", in: connections).map(\.id), ["c", "a"])
        XCTAssertEqual(JiraLinks.connections(for: known, preferred: "b", in: connections).map(\.id), ["a", "c"])
        let unknown = JiraLinks.placeholder(site: "https://other.atlassian.net", key: "K-1")
        XCTAssertTrue(JiraLinks.connections(for: unknown, preferred: "a", in: connections).isEmpty)
    }

    func testSiteNormalization() {
        XCTAssertEqual(JiraConnections.normalizedSite("https://minitok.atlassian.net/jira/software/c/projects/COM/list?jql=project%20%3D%20COM")?.absoluteString, "https://minitok.atlassian.net")
        XCTAssertEqual(JiraConnections.normalizedSite("acme.atlassian.net/browse/PAY-1")?.absoluteString, "https://acme.atlassian.net")
        XCTAssertEqual(JiraConnections.normalizedSite("https://jira.corp.example/jira/browse/PAY-1")?.absoluteString, "https://jira.corp.example/jira")
        XCTAssertEqual(JiraConnections.normalizedSite("https://corp.example/tracker/browse/PAY-1")?.absoluteString, "https://corp.example/tracker")
        XCTAssertNil(JiraConnections.normalizedSite("http://insecure.example"))
        XCTAssertNil(JiraConnections.normalizedSite("  "))
    }

    func testTablesAndPanelsBecomeReadableText() {
        let html = "<p>PR 2 of 2 for</p><div class=\"table-wrap\"><table><tbody><tr><td>\n  <a href=\"x\">COM-1563</a>\n</td><td>\n\n DONE \n</td></tr></tbody></table></div><p>&nbsp;</p><p>Next</p>"
        XCTAssertEqual(JiraClient.plainText(html), "PR 2 of 2 for\nCOM-1563 · DONE\n\nNext")
    }

    func testListsEndBeforeTheNextHeading() {
        let html = "<p><b>Precondition:</b></p><ul><li>New account</li><li>No attempt</li></ul><p><strong>Steps to Reproduce:</strong></p><ol><li>Open <code>app</code></li></ol>"
        let text = JiraClient.plainText(html)
        XCTAssertEqual(text, "**Precondition:**\n\n• New account\n• No attempt\n**Steps to Reproduce:**\n\n• Open `app`")
        XCTAssertEqual(JiraDescriptionBlock.parse(text), [
            .heading("Precondition:"), .bullet("New account"), .bullet("No attempt"),
            .gap, .heading("Steps to Reproduce:"), .bullet("Open `app`")
        ])
    }

    func testDescriptionHeadingsNeedToBeShort() {
        XCTAssertTrue(JiraDescriptionBlock.isHeading("Expected Result:"))
        XCTAssertFalse(JiraDescriptionBlock.isHeading("The ID verification section should display the initial status until:"))
        XCTAssertFalse(JiraDescriptionBlock.isHeading("Just a sentence"))
    }

    func testJiraUserWritesBackAccountIdOrName() {
        let cloud = JiraUser.parse(["accountId": "abc", "displayName": "Rafael", "avatarUrls": ["48x48": "https://x/a.png"]])
        XCTAssertEqual(cloud?.ref["accountId"] as? String, "abc")
        XCTAssertEqual(cloud?.avatar, "https://x/a.png")
        let server = JiraUser.parse(["name": "raff", "displayName": "Rafael"])
        XCTAssertEqual(server?.ref["name"] as? String, "raff")
        XCTAssertNil(JiraUser.parse(["accountId": "x"]))
    }

    func testDrafterKeepsOnlyTheFencedPrompt() {
        let body = String(repeating: "Fix the dead tap path and add tests. ", count: 4)
        let raw = "Ticket URL is missing, fill it in.\n\n```\n\(body)\n```\nThat's it."
        XCTAssertEqual(JiraPromptDrafter.clean(raw), body.trimmingCharacters(in: .whitespaces))
        XCTAssertEqual(JiraPromptDrafter.clean("  plain prompt  "), "plain prompt")
    }

    func testHaikuQuestionsAreParsed() {
        let raw = """
        Here you go {"status":"questions","findings":"use case returns early at a.dart:16","questions":[{"question":"Which actionType does the backend send for View integration?","why":"decides the branch","who":"backend","options":["dispatch","link"]},{"question":"","options":[]}]}
        """
        guard case .questions(let findings, let qs) = JiraPromptDrafter.outcome(raw) else { return XCTFail("expected questions") }
        XCTAssertEqual(findings, "use case returns early at a.dart:16")
        XCTAssertEqual(qs.count, 1)
        XCTAssertEqual(qs[0].askLabel, "Ask backend")
        XCTAssertEqual(qs[0].options, ["dispatch", "link"])
        guard case .ready(let p) = JiraPromptDrafter.outcome(#"{"status":"ready","prompt":"Fix it"}"#) else { return XCTFail() }
        XCTAssertEqual(p, "Fix it")
        guard case .ready(let plain) = JiraPromptDrafter.outcome("Just a prompt") else { return XCTFail() }
        XCTAssertEqual(plain, "Just a prompt")
    }
}
