import XCTest
@testable import PullYard

final class ActivityNotifierTests: XCTestCase {
    private func item(_ n: Int, ci: String? = nil, decision: String? = nil, updated: TimeInterval = 1000) -> ActivityItem {
        ActivityItem(id: "https://github.com/o/r/pull/\(n)", ref: ItemRef(repo: RepoRef(owner: "o", name: "r"), number: n), title: "PR \(n)", updatedAt: Date(timeIntervalSince1970: updated), ciState: ci, reviewDecision: decision)
    }

    func testFirstLoadIsSilent() {
        var t = ActivityTracker()
        XCTAssertEqual(t.update(reviews: [item(1), item(2)], reviewTotal: 2, mine: [item(3, ci: "FAILURE", decision: "APPROVED")]), [])
    }

    func testNewReviewRequest() {
        var t = ActivityTracker()
        _ = t.update(reviews: [item(1)], reviewTotal: 1, mine: nil)
        XCTAssertEqual(t.update(reviews: [item(2), item(1)], reviewTotal: 2, mine: nil), [.reviewRequested(item(2))])
        XCTAssertEqual(t.update(reviews: [item(2), item(1)], reviewTotal: 2, mine: nil), [])
    }

    func testFailedFetchDoesNotPrime() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: nil)
        XCTAssertEqual(t.update(reviews: [item(1)], reviewTotal: 1, mine: nil), [])
        _ = t.update(reviews: nil, reviewTotal: 0, mine: nil)
        XCTAssertEqual(t.update(reviews: [item(1), item(2)], reviewTotal: 2, mine: nil), [.reviewRequested(item(2))])
    }

    func testTruncatedListOnlyCountsGrowth() {
        var t = ActivityTracker()
        _ = t.update(reviews: [item(1), item(2)], reviewTotal: 15, mine: nil)
        XCTAssertEqual(t.update(reviews: [item(3), item(1)], reviewTotal: 15, mine: nil), [])
        XCTAssertEqual(t.update(reviews: [item(4), item(5), item(3)], reviewTotal: 16, mine: nil), [.reviewRequested(item(4))])
    }

    func testCIFailureTransition() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [item(1, ci: "PENDING"), item(2, ci: "FAILURE")])
        let events = t.update(reviews: nil, reviewTotal: 0, mine: [item(1, ci: "FAILURE"), item(2, ci: "ERROR")])
        XCTAssertEqual(events, [.ciFailed(item(1, ci: "FAILURE"))])
        XCTAssertEqual(t.update(reviews: nil, reviewTotal: 0, mine: [item(1, ci: "FAILURE")]), [])
    }

    func testCIFailureIgnoresNewlySeenPR() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [])
        XCTAssertEqual(t.update(reviews: nil, reviewTotal: 0, mine: [item(1, ci: "FAILURE")]), [])
    }

    func testReviewDecisionTransitions() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [item(1, decision: "REVIEW_REQUIRED"), item(2)])
        let events = t.update(reviews: nil, reviewTotal: 0, mine: [item(1, decision: "APPROVED"), item(2, decision: "CHANGES_REQUESTED")])
        XCTAssertEqual(events, [.approved(item(1, decision: "APPROVED")), .changesRequested(item(2, decision: "CHANGES_REQUESTED"))])
        XCTAssertEqual(t.update(reviews: nil, reviewTotal: 0, mine: [item(1, decision: "APPROVED")]), [])
    }

    func testEventKeysAndKinds() {
        let a = ActivityEvent.ciFailed(item(1, updated: 10))
        XCTAssertEqual(a.kind, .ciFailed)
        XCTAssertNotEqual(a.key, ActivityEvent.ciFailed(item(1, updated: 20)).key)
        XCTAssertNotEqual(a.key, ActivityEvent.reviewRequested(item(1, updated: 10)).key)
        XCTAssertEqual(ActivityEvent.approved(item(1)).kind, .reviewDecision)
    }

    func testRecentEventsDedupesAndCaps() {
        var r = RecentEvents(limit: 2)
        XCTAssertTrue(r.insert("a"))
        XCTAssertFalse(r.insert("a"))
        XCTAssertTrue(r.insert("b"))
        XCTAssertTrue(r.insert("c"))
        XCTAssertEqual(r.keys, ["b", "c"])
        XCTAssertTrue(r.insert("a"))
    }

    func testTargetRoundTrip() {
        let t = ActivityTarget(url: "https://github.com/o/r/pull/1", repo: "o/r", number: 1, account: "acct")
        let back = ActivityTarget(userInfo: t.userInfo)
        XCTAssertEqual(back?.repo, "o/r")
        XCTAssertEqual(back?.number, 1)
        XCTAssertEqual(back?.account, "acct")
        XCTAssertNil(ActivityTarget(userInfo: ["x": 1]))
    }

    func testDockBadgeCount() {
        XCTAssertEqual(DockBadge.count(reviews: 3, agents: 2, enabled: true, includesAgents: true), 5)
        XCTAssertEqual(DockBadge.count(reviews: 3, agents: 2, enabled: true, includesAgents: false), 3)
        XCTAssertEqual(DockBadge.count(reviews: 3, agents: 2, enabled: false, includesAgents: true), 0)
    }

    private func mine(_ n: Int, ci: String? = nil, decision: String? = nil, draft: Bool = false, mergeable: String? = "MERGEABLE") -> ActivityItem {
        ActivityItem(id: "https://github.com/o/r/pull/\(n)", ref: ItemRef(repo: RepoRef(owner: "o", name: "r"), number: n), title: "PR \(n)", updatedAt: Date(timeIntervalSince1970: 1000), ciState: ci, reviewDecision: decision, nodeID: "N\(n)", mergeable: mergeable, isDraft: draft)
    }

    func testReadyToMergeWinsOverApprovedAndGreenInSameTick() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [mine(1, ci: "FAILURE", decision: "REVIEW_REQUIRED")])
        let events = t.update(reviews: nil, reviewTotal: 0, mine: [mine(1, ci: "SUCCESS", decision: "APPROVED")])
        XCTAssertEqual(events, [.readyToMerge(mine(1, ci: "SUCCESS", decision: "APPROVED"))])
        XCTAssertEqual(t.update(reviews: nil, reviewTotal: 0, mine: [mine(1, ci: "SUCCESS", decision: "APPROVED")]), [])
    }

    func testReadyNeedsNonDraftAndNoConflicts() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [mine(1, ci: "PENDING", decision: "APPROVED", draft: true), mine(2, ci: "PENDING", decision: "APPROVED", mergeable: "CONFLICTING")])
        let events = t.update(reviews: nil, reviewTotal: 0, mine: [mine(1, ci: "SUCCESS", decision: "APPROVED", draft: true), mine(2, ci: "SUCCESS", decision: "APPROVED", mergeable: "CONFLICTING")])
        XCTAssertFalse(events.contains { if case .readyToMerge = $0 { return true } else { return false } })
    }

    func testGreenAgainOnlyFromFailure() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [mine(1, ci: "FAILURE"), mine(2, ci: "PENDING")])
        let events = t.update(reviews: nil, reviewTotal: 0, mine: [mine(1, ci: "SUCCESS"), mine(2, ci: "SUCCESS")])
        XCTAssertEqual(events, [.ciGreen(mine(1, ci: "SUCCESS"))])
        XCTAssertEqual(events.first?.kind, .ciFailed)
        XCTAssertEqual(events.first?.tier, .low)
    }

    func testDepartedOnlyAfterPrimedAndSuccessfulFetch() {
        var t = ActivityTracker()
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [mine(1), mine(2)])
        XCTAssertEqual(t.departed, [])
        _ = t.update(reviews: nil, reviewTotal: 0, mine: nil)
        XCTAssertEqual(t.departed, [])
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [mine(2)])
        XCTAssertEqual(t.departed.map(\.nodeID), ["N1"])
        _ = t.update(reviews: nil, reviewTotal: 0, mine: [mine(2)])
        XCTAssertEqual(t.departed, [])
    }

    func testHarborFragmentsGroupAndRank() {
        let since = Date(timeIntervalSince1970: 100)
        let entries = [
            HarborEntry(id: "a", kind: .approved, url: "u975", repo: "o/r", number: 975, at: Date(timeIntervalSince1970: 50)),
            HarborEntry(id: "b", kind: .approved, url: "u975", repo: "o/r", number: 975, at: Date(timeIntervalSince1970: 150)),
            HarborEntry(id: "c", kind: .ready, url: "u975", repo: "o/r", number: 975, at: Date(timeIntervalSince1970: 160)),
            HarborEntry(id: "d", kind: .green, url: "u989", repo: "o/r", number: 989, at: Date(timeIntervalSince1970: 170)),
            HarborEntry(id: "e", kind: .newReview, url: "u1", repo: "o/r", number: 1, at: Date(timeIntervalSince1970: 180)),
        ]
        XCTAssertEqual(HarborSummary.fragments(entries, since: since, prefix: "#").map(\.text), ["#975 ready to merge", "#989 green again", "1 new review"])
    }

    func testDayTallyResetsAtNewDay() {
        var tally = DayTally(day: "", keys: [])
        XCTAssertTrue(tally.add("a", on: "2026-12-1"))
        XCTAssertFalse(tally.add("a", on: "2026-12-1"))
        XCTAssertTrue(tally.add("b", on: "2026-12-1"))
        XCTAssertEqual(tally.count(on: "2026-12-1"), 2)
        XCTAssertEqual(tally.count(on: "2026-12-2"), 0)
        XCTAssertTrue(tally.add("a", on: "2026-12-2"))
        XCTAssertEqual(tally.count(on: "2026-12-2"), 1)
    }

    func testHarborAge() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(Sailing.harborAge(from: now.addingTimeInterval(-600), to: now), "under an hour in harbor")
        XCTAssertEqual(Sailing.harborAge(from: now.addingTimeInterval(-3 * 3600), to: now), "3 hours in harbor")
        XCTAssertEqual(Sailing.harborAge(from: now.addingTimeInterval(-3 * 86_400 - 60), to: now), "3 days in harbor")
        XCTAssertNil(Sailing.harborAge(from: nil, to: now))
    }

    func testFixLaunchJudgement() {
        let launch = CIFixLaunch(tabID: nil, target: .app, headOid: "aaa", at: Date(timeIntervalSince1970: 0))
        XCTAssertNil(launch.judged(head: "aaa", ci: "SUCCESS", failed: nil))
        XCTAssertNil(launch.judged(head: "bbb", ci: "PENDING", failed: nil))
        let failed = launch.judged(head: "bbb", ci: "FAILURE", failed: 1)
        XCTAssertEqual(failed?.outcome, .failed(oid: "bbb", count: 1))
        XCTAssertNil(failed?.judged(head: "bbb", ci: "FAILURE", failed: nil))
        let landed = failed?.judged(head: "ccc", ci: "SUCCESS", failed: nil, now: Date(timeIntervalSince1970: 60))
        XCTAssertEqual(landed?.outcome, .landed(oid: "ccc", at: Date(timeIntervalSince1970: 60)))
        XCTAssertNil(landed?.judged(head: "ddd", ci: "FAILURE", failed: 2))
    }

    func testAgentTurnPullNumber() {
        XCTAssertEqual(AgentTurnSummary.pullNumber("Creating pull request\nhttps://github.com/o/r/pull/1001\n"), 1001)
        XCTAssertNil(AgentTurnSummary.pullNumber("nothing here"))
    }
}
