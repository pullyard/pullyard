import XCTest
import StackNotesKit
@testable import PullYard

final class JiraStub: URLProtocol {
    typealias Reply = (Int, String) -> Void
    nonisolated(unsafe) static var handler: ((String, String, @escaping Reply) -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "jira.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        Self.handler?(request.httpMethod ?? "GET", url.path + "?" + (url.query ?? "")) { status, body in
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(body.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class JiraSafetyTests: XCTestCase {
    private let client = JiraClient(base: URL(string: "https://jira.test")!, authorization: "Bearer t")
    private let todo = JiraBoardColumn(name: "To Do", statusIDs: ["1"]), done = JiraBoardColumn(name: "Done", statusIDs: ["2"])
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("jira-\(UUID().uuidString)")
        URLProtocol.registerClass(JiraStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(JiraStub.self)
        JiraStub.handler = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func json(_ key: String, status: String = "1") -> String {
        #"{"key":"\#(key)","fields":{"summary":"\#(key)","status":{"id":"\#(status)","name":"\#(status == "1" ? "To Do" : "Done")","statusCategory":{"key":"new"}}}}"#
    }

    private func page(_ issues: [String]) -> String { #"{"total":\#(issues.count),"issues":[\#(issues.joined(separator: ","))]}"# }

    private func issue(_ key: String, status: String = "1") -> JiraIssue {
        JiraIssue(key: key, summary: key, status: status == "1" ? "To Do" : "Done", statusCategory: "new", type: nil, priority: nil, assignee: nil,
                  assigneeAvatar: nil, reporter: nil, description: "", url: "", updated: nil, connectionID: "c", statusID: status)
    }

    private func boardModel(_ issues: [JiraIssue]) throws -> JiraBoardModel {
        var snap = JiraBoardSnapshot()
        snap.board = JiraBoard(id: 1, name: "B", type: "scrum", projectKey: "K")
        snap.boards = [snap.board!]
        snap.columns = [todo, done]
        snap.sprint = JiraSprint(id: 5, name: "S", endDate: nil)
        snap.issues = issues
        snap.fetchedAt = Date()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(snap).write(to: folder.appendingPathComponent("c.json"))
        let client = client
        return JiraBoardModel(directory: folder, connection: "c") { _ in client }
    }

    private func wait(_ what: String, until ready: () -> Bool) async {
        for _ in 0..<400 where !ready() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), what)
    }

    func testAWebPageIsNotASuccessfulWrite() async {
        let writes: [(String, () async throws -> Void)] = [
            ("transition", { try await self.client.transition("K-1", to: "3") }),
            ("rank", { try await self.client.rank("K-1", before: "K-2") }),
            ("update", { try await self.client.update("K-1", fields: ["description": "x"]) }),
            ("assign", { try await self.client.assign("K-1", to: nil) }),
            ("sprint", { try await self.client.move("K-1", toSprint: 5) }),
            ("backlog", { try await self.client.move("K-1", toSprint: nil) })
        ]
        for (name, write) in writes {
            JiraStub.handler = { _, _, reply in reply(200, "<html><body>Sign in</body></html>") }
            do { try await write(); XCTFail("\(name) took a web page for success") } catch {}
            JiraStub.handler = { _, _, reply in reply(204, "") }
            do { try await write() } catch { XCTFail("\(name): \(error)") }
        }
        JiraStub.handler = { _, _, reply in reply(200, "<html></html>") }
        do { try await client.comment("K-1", body: "x"); XCTFail("comment") } catch {}
        JiraStub.handler = { _, _, reply in reply(201, #"{"id":"9"}"#) }
        do { try await client.comment("K-1", body: "x") } catch { XCTFail("\(error)") }
        JiraStub.handler = { _, _, reply in reply(207, #"{"entries":[{"issueId":1,"status":400,"errors":["No rank"]}]}"#) }
        do { try await client.rank("K-1", before: "K-2"); XCTFail("207") } catch { XCTAssertEqual(error.localizedDescription, "No rank") }
        JiraStub.handler = { _, _, reply in reply(400, #"{"errorMessages":[],"errors":{"resolution":"Resolution is required."}}"#) }
        do { try await client.transition("K-1", to: "3"); XCTFail("400") } catch { XCTAssertTrue(error.localizedDescription.contains("Resolution is required."), error.localizedDescription) }
    }

    func testARefusedMoveUndoesOnlyItself() async throws {
        let model = try boardModel([issue("K-1"), issue("K-2"), issue("K-3")])
        var refuse: JiraStub.Reply?
        JiraStub.handler = { method, path, reply in
            if path.contains("K-2/transitions"), method == "GET" { refuse = reply; return }
            reply(method == "GET" ? 200 : 204, method == "GET" ? #"{"transitions":[{"id":"7","name":"Finish","to":{"id":"2","name":"Done"}}]}"# : "")
        }
        let refused = Task { await model.move("K-2", to: done) }
        await wait("the first move asks Jira") { refuse != nil }
        XCTAssertEqual(model.issues.first { $0.key == "K-2" }?.statusID, "2")
        await model.move("K-1", to: done)
        var newer = issue("K-3")
        newer.labels = ["new"]
        model.replace(newer)
        refuse?(200, #"{"transitions":[]}"#)
        await refused.value
        XCTAssertEqual(model.issues.first { $0.key == "K-2" }?.statusID, "1")
        XCTAssertEqual(model.issues.first { $0.key == "K-1" }?.statusID, "2", "another move stays")
        XCTAssertEqual(model.issues.first { $0.key == "K-3" }?.labels, ["new"], "newer data stays")
        XCTAssertEqual(model.issues.filter { $0.statusID == "1" }.map(\.key), ["K-2", "K-3"])
        XCTAssertNotNil(model.error)
    }

    func testAnOlderLoadDoesNotBringAMovedCardBack() async throws {
        let model = try boardModel([issue("K-1"), issue("K-2")])
        var load: JiraStub.Reply?
        let old = page([json("K-1"), json("K-2")])
        JiraStub.handler = { method, path, reply in
            if path.contains("/sprint/5/issue") { load = reply; return }
            if path.contains("/sprint?") { return reply(200, #"{"values":[{"id":5,"name":"S"}]}"#) }
            if path.contains("/configuration") { return reply(200, "{}") }
            reply(method == "GET" ? 200 : 204, method == "GET" ? #"{"transitions":[{"id":"7","name":"Finish","to":{"id":"2","name":"Done"}}]}"# : "")
        }
        let loading = Task { await model.loadBoard() }
        await wait("the load asks Jira") { load != nil }
        await model.move("K-1", to: done)
        load?(200, old)
        await loading.value
        XCTAssertEqual(model.issues.first { $0.key == "K-1" }?.statusID, "2")
        load = nil
        let next = Task { await model.loadBoard() }
        await wait("the next load asks Jira") { load != nil }
        load?(200, old)
        await next.value
        XCTAssertEqual(model.issues.first { $0.key == "K-1" }?.statusID, "1", "a load that started later is right")
    }

    func testAFailedSprintRequestKeepsTheBoard() async throws {
        let model = try boardModel([issue("K-1")])
        var asked: [String] = []
        JiraStub.handler = { _, path, reply in
            asked.append(path)
            if path.contains("/sprint?") { return reply(500, "") }
            reply(200, path.contains("/configuration") ? "{}" : self.page([self.json("K-8"), self.json("K-9")]))
        }
        await model.loadBoard()
        XCTAssertEqual(model.issues.map(\.key), ["K-1"])
        XCTAssertEqual(model.sprint?.id, 5)
        XCTAssertNotNil(model.error)
        JiraStub.handler = { _, path, reply in
            asked.append(path)
            reply(200, path.contains("/sprint?") ? #"{"values":[]}"# : path.contains("/configuration") ? "{}" : self.page([self.json("K-9")]))
        }
        await model.loadBoard()
        XCTAssertEqual(model.issues, [], "no active sprint is not the whole backlog")
        XCTAssertFalse(asked.contains { $0.contains("/board/1/issue") })
    }

    func testDroppingACardWhereItIsAsksNothing() {
        let column = ["A", "B", "C"]
        XCTAssertTrue(JiraBoardMove.changesNothing("C", before: nil, column: column))
        XCTAssertTrue(JiraBoardMove.changesNothing("A", before: "B", column: column))
        XCTAssertFalse(JiraBoardMove.changesNothing("A", before: "C", column: column))
        XCTAssertFalse(JiraBoardMove.changesNothing("A", before: nil, column: column))
    }

    func testARefusedSprintMoveUndoesOnlyItself() {
        let sprint = JiraBacklogSprint(id: 5, name: "S", state: "active")
        let old = JiraBacklogSnapshot.build(sprints: [sprint], issues: [5: [issue("K-1"), issue("K-2"), issue("K-3")]], backlog: [])
        let both = old.moving("K-2", toSprint: nil).moving("K-1", toSprint: nil)
        let back = both.restoring("K-2", from: old)
        XCTAssertEqual(back.sections.map { $0.issues.map(\.key) }, [["K-2", "K-3"], ["K-1"]])
        XCTAssertEqual(old.restoring("K-2", from: old), old)
    }

    func testAnEditedImplementPromptSurvivesGoingBack() {
        var kept = JiraImplementPrompt()
        kept.open(template: "short")
        XCTAssertTrue(kept.wantsDraft(in: "/a"))
        kept.open(template: "short and description")
        XCTAssertEqual(kept.text, "short and description")
        kept.text = "written"
        kept.drafted = "written"
        kept.draftedFolder = "/a"
        XCTAssertFalse(kept.wantsDraft(in: "/a"))
        XCTAssertTrue(kept.wantsDraft(in: "/b"))
        kept.text = "mine"
        kept.open(template: "newer")
        XCTAssertEqual(kept.text, "mine")
        XCTAssertFalse(kept.wantsDraft(in: "/b"))
    }

    func testADescriptionThatDidNotLoadCannotBeSaved() async {
        var writes = 0
        var raw = "old", description = 500, meta = #"{"fields":{"description":{}}}"#
        JiraStub.handler = { method, path, reply in
            if method == "PUT" { writes += 1; return reply(204, "") }
            if path.contains("editmeta") { return reply(meta.isEmpty ? 403 : 200, meta) }
            if path.contains("agile") { return reply(404, "") }
            reply(description, #"{"fields":{"description":"\#(raw)"}}"#)
        }
        let draft = JiraDescriptionDraft()
        await draft.load("K-1", client: client)
        guard case .failed = draft.phase else { return XCTFail("\(draft.phase)") }
        draft.text = "typed"
        var saved = await draft.save("K-1", client: client)
        XCTAssertFalse(saved)
        await draft.load("K-1", client: nil)
        guard case .failed = draft.phase else { return XCTFail("\(draft.phase)") }

        description = 200
        for rights in ["", #"{"fields":{"summary":{}}}"#] {
            meta = rights
            await draft.load("K-1", client: client)
            guard case .locked = draft.phase else { return XCTFail("\(draft.phase)") }
            draft.text = "typed"
            saved = await draft.save("K-1", client: client)
            XCTAssertFalse(saved)
        }

        meta = #"{"fields":{"description":{}}}"#
        await draft.load("K-1", client: client)
        XCTAssertEqual(draft.text, "old")
        XCTAssertFalse(draft.changed)
        draft.text = "mine"
        XCTAssertTrue(draft.changed)
        raw = "theirs"
        saved = await draft.save("K-1", client: client)
        XCTAssertFalse(saved)
        XCTAssertTrue(draft.conflict)
        XCTAssertEqual(writes, 0)
        saved = await draft.save("K-1", client: client, overwrite: true)
        XCTAssertTrue(saved)
        XCTAssertEqual(writes, 1)
    }

    func testNothingIsEditableWithoutRights() {
        XCTAssertFalse(JiraEditInfo().can("assignee"))
        XCTAssertTrue(JiraEditInfo(editable: ["assignee"]).can("assignee"))
        XCTAssertFalse(JiraEditInfo(editable: ["assignee"]).can("description"))
    }

    func testASocketInUseIsNoticed() throws {
        let path = "/tmp/py-\(UUID().uuidString.prefix(8)).sock"
        XCTAssertFalse(AgentSocket.isServed(path))
        var addr = try XCTUnwrap(AgentSocket.address(path))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { unlink(path) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 4), 0)
        XCTAssertTrue(AgentSocket.isServed(path))
        close(fd)
        XCTAssertFalse(AgentSocket.isServed(path), "a socket file left by a quit app is free")
    }
}
