import XCTest
@testable import PullYard

final class InspectorTabTests: XCTestCase {
    func testOrderFallsBackToDefaultAndKeepsUnknownTabsLast() {
        XCTAssertEqual(InspectorTab.ordered(""), InspectorTab.allCases)
        XCTAssertEqual(InspectorTab.ordered("tasks,gone,changes,tasks"), [.pipeline, .tasks, .changes, .files, .pr])
    }

    func testDroppingATabTakesTheTargetsPlace() {
        let swapped = InspectorTab.moving(.changes, onto: .tasks, in: "")
        XCTAssertEqual(InspectorTab.ordered(swapped), [.pipeline, .tasks, .changes, .files, .pr])
        XCTAssertEqual(InspectorTab.ordered(InspectorTab.moving(.changes, onto: .tasks, in: swapped)), InspectorTab.allCases)
        XCTAssertEqual(InspectorTab.ordered(InspectorTab.moving(.pr, onto: .changes, in: "")), [.pipeline, .pr, .changes, .tasks, .files])
        XCTAssertEqual(InspectorTab.moving(.pr, onto: .pr, in: "x"), "x")
        XCTAssertEqual(InspectorTab.ordered(InspectorTab.moving(.pipeline, onto: .changes, in: "")), [.changes, .pipeline, .tasks, .files, .pr])
    }
}
