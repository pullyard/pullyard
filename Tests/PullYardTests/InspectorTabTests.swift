import XCTest
@testable import PullYard

final class InspectorTabTests: XCTestCase {
    func testOrderFallsBackToDefaultAndKeepsUnknownTabsLast() {
        XCTAssertEqual(InspectorTab.ordered(""), InspectorTab.allCases)
        XCTAssertEqual(InspectorTab.ordered("tasks,gone,changes,tasks"), [.tasks, .changes, .files, .pr])
    }

    func testDroppingATabTakesTheTargetsPlace() {
        let swapped = InspectorTab.moving(.changes, onto: .tasks, in: "")
        XCTAssertEqual(InspectorTab.ordered(swapped), [.tasks, .changes, .files, .pr])
        XCTAssertEqual(InspectorTab.ordered(InspectorTab.moving(.changes, onto: .tasks, in: swapped)), InspectorTab.allCases)
        XCTAssertEqual(InspectorTab.ordered(InspectorTab.moving(.pr, onto: .changes, in: "")), [.pr, .changes, .tasks, .files])
        XCTAssertEqual(InspectorTab.moving(.pr, onto: .pr, in: "x"), "x")
    }
}
