import XCTest
@testable import PullYard

final class ClaudeUsageFetcherTests: XCTestCase {
    func testParsesOAuthUsageWindows() throws {
        let json = """
        {"five_hour":{"utilization":34.0,"resets_at":"2026-12-03T15:00:00.123456+00:00"},
         "seven_day":{"utilization":12,"resets_at":"2026-12-08T09:00:00Z"},
         "seven_day_opus":null,
         "extra_usage":{"is_enabled":false}}
        """
        let windows = try XCTUnwrap(ClaudeUsageFetcher.parse(Data(json.utf8)))
        let byKey = Dictionary(uniqueKeysWithValues: windows.map { ($0.key, $0) })
        XCTAssertEqual(byKey.count, 2)
        XCTAssertEqual(try XCTUnwrap(byKey["five_hour"]).utilization, 0.34, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(byKey["seven_day"]).utilization, 0.12, accuracy: 0.0001)
        XCTAssertNotNil(byKey["seven_day"]?.resetsAt)
    }

    func testRejectsBodyWithoutWindows() {
        XCTAssertNil(ClaudeUsageFetcher.parse(Data("{\"error\":\"nope\"}".utf8)))
        XCTAssertNil(ClaudeUsageFetcher.parse(Data("not json".utf8)))
    }
}
