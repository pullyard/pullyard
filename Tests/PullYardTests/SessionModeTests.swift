import XCTest
@testable import PullYard

@MainActor
final class SessionModeTests: XCTestCase {
    private func transcript(_ lines: [String]) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mode-\(UUID().uuidString).jsonl")
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func user(_ mode: String, extra: String = "") -> String {
        #"{"type":"user","permissionMode":"\#(mode)"\#(extra),"message":{"role":"user","content":"hi"}}"#
    }

    private func settled(_ chat: ChatSession) async throws {
        for _ in 0..<100 where chat.historyLoading { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
    }

    func testReadsTheLastModeOfTheSessionItself() throws {
        XCTAssertNil(ChatSession.lastMode(in: try transcript([#"{"type":"assistant"}"#])))
        XCTAssertNil(ChatSession.lastMode(in: URL(fileURLWithPath: "/nonexistent.jsonl")))
        let file = try transcript([
            user("auto"), user("plan"), user("auto", extra: #","isSidechain":true"#),
            #"{"type":"user","toolUseResult":{"permissionMode":"auto"}}"#, #"{"type":"user","permissionMode":"au"#,
        ])
        XCTAssertEqual(ChatSession.lastMode(in: file), "plan")
        XCTAssertEqual(ChatSession.lastMode(in: try transcript([user("manual")])), "default")
    }

    func testAPastSessionOnlyTightensTheMode() {
        XCTAssertEqual(ChatSession.stricterMode("plan", "auto"), "plan")
        XCTAssertEqual(ChatSession.stricterMode("default", "acceptEdits"), "default")
        XCTAssertEqual(ChatSession.stricterMode("bypassPermissions", "default"), "default")
        XCTAssertEqual(ChatSession.stricterMode("unknown", "auto"), "auto")
    }

    func testAWakeRightAfterOpeningWaitsForTheSessionsOwnMode() async throws {
        let chat = ChatSession(folder: "/nonexistent-\(UUID().uuidString)", configDir: nil)
        chat.permissionMode = "auto"
        chat.sessionId = "s"
        chat.loadHistory(from: try transcript([user("plan")]))
        chat.wake()
        XCTAssertNil(chat.lastError)
        try await settled(chat)
        XCTAssertEqual(chat.permissionMode, "plan")
        XCTAssertNotNil(chat.lastError)
        XCTAssertFalse(chat.running)
    }

    func testAModePickedMeanwhileWinsAndAClosedChatDoesNotStart() async throws {
        let chat = ChatSession(folder: "/nonexistent-\(UUID().uuidString)", configDir: nil)
        chat.permissionMode = "auto"
        chat.sessionId = "s"
        chat.loadHistory(from: try transcript([user("plan")]))
        chat.setPermissionMode("acceptEdits")
        chat.wake()
        chat.stop()
        try await settled(chat)
        XCTAssertEqual(chat.permissionMode, "acceptEdits")
        XCTAssertNil(chat.lastError)
    }
}
