import XCTest
@testable import PullYard

final class DeviceFlowTests: XCTestCase {
    private let code = DeviceCode(deviceCode: "dc", userCode: "ABCD-1234", verificationUri: "https://github.com/login/device", expiresIn: 900, interval: 5)
    private let pending: Result<[String: Any], Error> = .success(["error": "authorization_pending"])
    private let token: Result<[String: Any], Error> = .success(["access_token": "t"])
    private let offline: Result<[String: Any], Error> = .failure(URLError(.notConnectedToInternet))

    func testPollSurvivesShortNetworkTrouble() async throws {
        var steps = [pending, offline, offline, offline, offline, pending, offline, token]
        let result = try await DeviceFlow.poll(clientID: "id", code: code, send: { _, _, _ in try steps.removeFirst().get() }, wait: { _ in })
        XCTAssertEqual(result.accessToken, "t")
    }

    func testPollGivesUpAfterFiveFailuresInARow() async {
        var steps = [offline, offline, offline, offline, offline, token]
        do {
            _ = try await DeviceFlow.poll(clientID: "id", code: code, send: { _, _, _ in try steps.removeFirst().get() }, wait: { _ in })
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertEqual(steps.count, 1)
    }

    func testPollStopsAtOnceWhenRefused() async {
        var steps: [Result<[String: Any], Error>] = [.success(["error": "access_denied"]), token]
        do {
            _ = try await DeviceFlow.poll(clientID: "id", code: code, send: { _, _, _ in try steps.removeFirst().get() }, wait: { _ in })
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sign-in was cancelled in the browser.")
        }
        XCTAssertEqual(steps.count, 1)
    }
}
