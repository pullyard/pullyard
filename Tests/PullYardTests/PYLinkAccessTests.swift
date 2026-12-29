import XCTest
@testable import PullYard

@MainActor
final class PYLinkAccessTests: XCTestCase {
    private var suite = ""
    private var store: UserDefaults!

    override func setUp() {
        suite = "PYLinkAccessTests." + UUID().uuidString
        store = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        store.removePersistentDomain(forName: suite)
    }

    func testHiddenByDefaultEvenWhenADevBuildLeftItEnabled() {
        store.set(true, forKey: PYLinkAccess.enabledKey)
        var access = PYLinkAccess(defaults: store)
        XCTAssertFalse(access.revealed)
        XCTAssertFalse(access.allowsServer)
        access.setEnabled(true)
        XCTAssertFalse(access.allowsServer)
    }

    func testRevealPersistsButKeepsTheConnectionOff() {
        store.set(true, forKey: PYLinkAccess.enabledKey)
        var access = PYLinkAccess(defaults: store)
        access.reveal()
        XCTAssertTrue(access.revealed)
        XCTAssertFalse(access.enabled)
        XCTAssertTrue(PYLinkAccess(defaults: store).revealed)
        XCTAssertFalse(PYLinkAccess(defaults: store).allowsServer)
        access.setEnabled(true)
        access.reveal()
        XCTAssertTrue(access.allowsServer)
        XCTAssertTrue(PYLinkAccess(defaults: store).allowsServer)
    }

    func testHideTurnsTheConnectionOffForGood() {
        var access = PYLinkAccess(defaults: store)
        access.reveal()
        access.setEnabled(true)
        access.hide()
        XCTAssertFalse(access.allowsServer)
        XCTAssertFalse(PYLinkAccess(defaults: store).revealed)
        access.reveal()
        XCTAssertFalse(access.allowsServer)
    }

    func testSevenQuickClicksReveal() {
        var clicks = PYLinkRevealClicks()
        let start = Date(timeIntervalSince1970: 1_000)
        let results = (0..<7).map { clicks.click(at: start.addingTimeInterval(Double($0) * 0.3)) }
        XCTAssertEqual(results, [false, false, false, false, false, false, true])
        XCTAssertFalse(clicks.click(at: start.addingTimeInterval(2.1)))
    }

    func testAPauseStartsTheCountAgain() {
        var clicks = PYLinkRevealClicks()
        let start = Date(timeIntervalSince1970: 1_000)
        for i in 0..<6 { XCTAssertFalse(clicks.click(at: start.addingTimeInterval(Double(i) * 0.3))) }
        XCTAssertFalse(clicks.click(at: start.addingTimeInterval(10)))
    }

    func testTabIsListedOnlyWhenRevealed() {
        XCTAssertFalse(SettingsTab.visible(iphone: false).contains { $0.id == SettingsTab.iphone })
        XCTAssertEqual(SettingsTab.visible(iphone: true).map(\.id), SettingsTab.all.map(\.id))
    }

    func testHiddenServerRefusesEveryStart() {
        let server = PYLinkServer.shared
        server.hide()
        server.enabled = true
        server.start()
        server.beginPairing()
        XCTAssertFalse(server.enabled)
        XCTAssertFalse(server.isListening)
        XCTAssertNil(server.pairing)
    }
}
