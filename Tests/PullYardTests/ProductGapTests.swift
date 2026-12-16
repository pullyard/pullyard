import XCTest
@testable import PullYard

final class ProductGapTests: XCTestCase {
    private func item(_ number: Int, ci: String? = nil, review: String? = nil, draft: Bool = false, threads: [(Bool, Bool)]? = nil) throws -> SearchItem {
        var json: [String: Any] = [
            "__typename": "PullRequest", "number": number, "title": "Item [\(number)]", "url": "https://github.com/acme/app/pull/\(number)",
            "prState": "OPEN", "isDraft": draft, "createdAt": "2026-11-20T10:00:00Z", "updatedAt": "2026-11-30T10:00:00Z",
            "repository": ["nameWithOwner": "acme/app"]
        ]
        if let review { json["reviewDecision"] = review }
        if let ci { json["commits"] = ["nodes": [["commit": ["statusCheckRollup": ["state": ci]]]]] }
        if let threads { json["threadFlags"] = ["nodes": threads.map { ["isResolved": $0.0, "isOutdated": $0.1] }] }
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SearchItem.self, from: data)
    }

    func testFixJobPrefersCommentsThenChecksThenConflicts() {
        XCTAssertEqual(AgentFixJob.pick(unresolved: 3, failing: 1, conflicts: true), .comments(3))
        XCTAssertEqual(AgentFixJob.pick(unresolved: 0, failing: 1, conflicts: true), .checks(1))
        XCTAssertEqual(AgentFixJob.pick(unresolved: 0, failing: 0, conflicts: true), .conflicts)
        XCTAssertNil(AgentFixJob.pick(unresolved: 0, failing: 0, conflicts: false))
        XCTAssertEqual(AgentFixJob.comments(3).title, "Fix 3 comments")
        XCTAssertEqual(AgentFixJob.comments(1).title, "Fix 1 comment")
        XCTAssertEqual(AgentFixJob.checks(1).title, "Fix failing check")
        XCTAssertEqual(AgentFixJob.checks(2).title, "Fix 2 failing checks")
        XCTAssertEqual(AgentFixJob.conflicts.title, "Resolve conflicts")
    }

    func testUnresolvedCountSkipsResolvedAndOutdated() throws {
        let pr = try item(1, threads: [(false, false), (false, false), (true, false), (false, true)])
        XCTAssertEqual(pr.unresolvedThreadCount, 2)
        XCTAssertNil(try item(2).unresolvedThreadCount)
    }

    func testFixableListNeedsCommentsOrFailingChecks() throws {
        let list = FixableItem.list([
            try item(1, ci: "SUCCESS", threads: [(false, false)]),
            try item(2, ci: "FAILURE", threads: []),
            try item(3, ci: "SUCCESS", threads: [(true, false)])
        ])
        XCTAssertEqual(list.map(\.item.number), [1, 2])
        XCTAssertEqual(list[0].reason, "1 unresolved comment")
        XCTAssertEqual(list[1].reason, "failing checks")
    }

    func testBotDetection() {
        XCTAssertTrue(ConversationBots.isBot("coderabbitai"))
        XCTAssertTrue(ConversationBots.isBot("dependabot[bot]"))
        XCTAssertTrue(ConversationBots.isBot("Copilot"))
        XCTAssertTrue(ConversationBots.isBot("github-actions"))
        XCTAssertTrue(ConversationBots.isBot("renovate-bot"))
        XCTAssertFalse(ConversationBots.isBot("octocat"))
        XCTAssertFalse(ConversationBots.isBot("robot-arm"))
        XCTAssertFalse(ConversationBots.isBot(nil as String?))
        XCTAssertTrue(ConversationBots.isBot(Actor(login: "changeset-bot", avatarUrl: nil, typename: "Bot")))
        XCTAssertFalse(ConversationBots.isBot(Actor(login: "octocat", avatarUrl: nil, typename: "User")))
        XCTAssertTrue(ConversationHTML.botBar(2, hidden: false).contains("Hide bots (2)"))
        XCTAssertTrue(ConversationHTML.botBar(2, hidden: true).contains("Show bots (2)"))
        XCTAssertEqual(ConversationHTML.botBar(0, hidden: false), "")
    }

    func testWeekLedgerCountsOnlyThisWeekAndDedupes() {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = ISO8601DateFormatter().date(from: "2026-12-02T12:00:00Z")!
        var ledger = WeekLedger()
        XCTAssertTrue(ledger.record(.review, key: "a", at: now))
        XCTAssertFalse(ledger.record(.review, key: "a", at: now))
        XCTAssertTrue(ledger.record(.review, key: "b", at: now.addingTimeInterval(-3600)))
        XCTAssertTrue(ledger.record(.merged, key: "pr1", at: now))
        XCTAssertTrue(ledger.record(.fixLanded, key: "f", at: now))
        XCTAssertTrue(ledger.record(.merged, key: "old", at: now.addingTimeInterval(-6 * 86_400)))
        let recap = ledger.recap(now: now, calendar: cal)
        XCTAssertEqual(recap, WeekRecap(reviews: 2, fixesLanded: 1, merged: 1))
        XCTAssertEqual(recap.line, "This week · 2 reviews · 1 agent fix landed · 1 merged")
        XCTAssertNil(WeekRecap().line)
    }

    func testStandupGroupsAndLinks() throws {
        let md = StandupStatus.markdown([
            try item(1, ci: "FAILURE"),
            try item(2, ci: "SUCCESS", review: "APPROVED"),
            try item(3, ci: "SUCCESS", review: "CHANGES_REQUESTED"),
            try item(4, ci: "PENDING", draft: true),
            try item(5, ci: "SUCCESS", review: "REVIEW_REQUIRED")
        ], prefix: "#", title: "My pull requests")
        XCTAssertTrue(md.contains("Failing checks (1)\n- [app#1](https://github.com/acme/app/pull/1) Item \\[1\\]"))
        XCTAssertTrue(md.contains("Ready to merge (1)\n- [app#2]"))
        XCTAssertTrue(md.contains("Changes requested (1)\n- [app#3]"))
        XCTAssertTrue(md.contains("Waiting for review (1)\n- [app#5]"))
        XCTAssertTrue(md.contains("Draft (1)\n- [app#4]"))
        let failing = md.range(of: "Failing checks")!.lowerBound
        let ready = md.range(of: "Ready to merge")!.lowerBound
        XCTAssertLessThan(failing, ready)
    }

    func testFeedbackURLCarriesOnlyVersionsAndForge() throws {
        let url = try XCTUnwrap(FeedbackLinks.url(.problem, appVersion: "2.15.0", macOS: "15.6.1", forge: "GitLab"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(url.host, "github.com")
        XCTAssertEqual(url.path, "/pullyard/pullyard/issues/new")
        XCTAssertEqual(items.first { $0.name == "labels" }?.value, "bug")
        let body = try XCTUnwrap(items.first { $0.name == "body" }?.value)
        XCTAssertTrue(body.hasSuffix("PullYard 2.15.0 · macOS 15.6.1 · GitLab"))
        XCTAssertEqual(Set(items.map(\.name)), ["labels", "body"])
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(FeedbackLinks.url(.feature, appVersion: "1", macOS: "1", forge: "GitHub")), resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "enhancement")
    }

    func testWhatsNewOnlyAfterAnUpdate() {
        XCTAssertFalse(WhatsNew.isUpdate(current: "2.16.0", lastSeen: nil))
        XCTAssertFalse(WhatsNew.isUpdate(current: "2.16.0", lastSeen: "2.16.0"))
        XCTAssertFalse(WhatsNew.isUpdate(current: "2.15.0", lastSeen: "2.16.0"))
        XCTAssertTrue(WhatsNew.isUpdate(current: "2.16.0", lastSeen: "2.15.0"))
        XCTAssertTrue(WhatsNew.isUpdate(current: "2.16.1", lastSeen: "2.16.0"))
    }

    func testWhatsNewReadsTheChangelogEntryForMac() throws {
        let html = """
        <article class="release" id="v2.16.0">
          <div class="side"><time class="date" datetime="2026-12-20">December 20, 2026</time></div>
          <div class="body">
            <h2>Boards &amp; more</h2>
            <p class="lede">A <b>new</b> board.</p>
            <div class="group g-new">
              <h3><i></i>New</h3>
              <ul>
                <li data-os="mac windows linux"><b>Jira board.</b> Drag cards with <code>⌘</code> held &rarr; done.</li>
                <li data-os="windows">Windows only.</li>
                <li><b>Sort lists</b> by updated.</li>
              </ul>
            </div>
            <div class="group g-fixed">
              <h3><i></i>Fixed</h3>
              <ul><li data-os="linux">Linux only.</li></ul>
            </div>
          </div>
        </article>
        <article class="release" id="v2.15.0">
          <div class="body"><h2>Older</h2>
            <div class="group g-improved"><h3><i></i>Improved</h3><ul><li>Faster.</li></ul></div>
          </div>
        </article>
        """
        let release = try XCTUnwrap(WhatsNewChangelog.parse(html, version: "2.16.0"))
        XCTAssertEqual(release.title, "Boards & more")
        XCTAssertEqual(release.lede, "A new board.")
        XCTAssertEqual(release.date, "December 20, 2026")
        XCTAssertEqual(release.groups.map(\.kind), [.new])
        XCTAssertEqual(release.groups[0].title, "New")
        XCTAssertEqual(release.groups[0].items.map(\.headline), ["Jira board", nil])
        XCTAssertEqual(String(release.groups[0].items[0].text.characters), "Drag cards with ⌘ held → done.")
        XCTAssertEqual(String(release.groups[0].items[1].text.characters), "Sort lists by updated.")
        XCTAssertEqual(WhatsNewChangelog.versions(html), ["2.16.0", "2.15.0"])
        XCTAssertNil(WhatsNewChangelog.parse(html, version: "2.17.0"))
        XCTAssertEqual(WhatsNewChangelog.latest(html, upTo: "2.15.4")?.version, "2.15.0")
        XCTAssertEqual(WhatsNewChangelog.latest(html, upTo: "2.17.0")?.version, "2.16.0")
    }

    func testWhatsNewPreviewHasEveryGroup() throws {
        let release = try XCTUnwrap(WhatsNewPreview.release)
        XCTAssertEqual(release.groups.map(\.kind), [.new, .improved, .fixed, .security])
        XCTAssertEqual(release.itemCount, 16)
    }

    func testWhatsNewParsesTheShippedChangelog() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../docs/changelog.html")
        let html = try String(contentsOf: url, encoding: .utf8)
        let release = try XCTUnwrap(WhatsNewChangelog.parse(html, version: "2.15.0"))
        XCTAssertFalse(release.title.isEmpty)
        XCTAssertGreaterThan(release.itemCount, 5)
        XCTAssertFalse(release.groups.flatMap(\.items).contains { String($0.text.characters).contains("<") || String($0.text.characters).contains("&") && String($0.text.characters).contains(";") })
    }

    func testMorningDigestDecision() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let nine = cal.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!
        let today = DayTally.today(nine)
        XCTAssertEqual(MorningDigest.decide(now: nine.addingTimeInterval(-60), minutes: 540, lastDay: nil, active: false, count: 3, calendar: cal), .wait)
        XCTAssertEqual(MorningDigest.decide(now: nine.addingTimeInterval(60), minutes: 540, lastDay: nil, active: false, count: 3, calendar: cal), .post)
        XCTAssertEqual(MorningDigest.decide(now: nine.addingTimeInterval(60), minutes: 540, lastDay: today, active: false, count: 3, calendar: cal), .wait)
        XCTAssertEqual(MorningDigest.decide(now: nine.addingTimeInterval(60), minutes: 540, lastDay: nil, active: true, count: 3, calendar: cal), .skipToday)
        XCTAssertEqual(MorningDigest.decide(now: nine.addingTimeInterval(60), minutes: 540, lastDay: nil, active: false, count: 0, calendar: cal), .skipToday)
        XCTAssertEqual(MorningDigest.decide(now: nine.addingTimeInterval(4 * 3600), minutes: 540, lastDay: nil, active: false, count: 3, calendar: cal), .skipToday)
    }

    func testCloneRemoteFromPullRequestURL() {
        XCTAssertEqual(CloneRoot.remote(fromPR: "https://github.com/acme/app/pull/12"), "https://github.com/acme/app.git")
        XCTAssertEqual(CloneRoot.remote(fromPR: "https://gitlab.com/g/sub/app/-/merge_requests/3"), "https://gitlab.com/g/sub/app.git")
        XCTAssertNil(CloneRoot.remote(fromPR: "https://example.com/x"))
        let gh = RepoCloner.command(repo: RepoRef(owner: "acme", name: "app"), remote: "r", destination: "/d", gh: "/bin/gh", isGitHub: true)
        XCTAssertEqual(gh.1, ["repo", "clone", "acme/app", "/d", "--", "--progress"])
        let git = RepoCloner.command(repo: RepoRef(owner: "acme", name: "app"), remote: "r", destination: "/d", gh: nil, isGitHub: true)
        XCTAssertEqual(git.0, "/usr/bin/git")
    }
}
