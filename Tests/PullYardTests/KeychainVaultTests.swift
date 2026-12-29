import XCTest
@testable import PullYard

final class KeychainVaultTests: XCTestCase {
    private var items: MemoryKeychainItems!
    private let service = Keychain.service
    private let token = Keychain.defaultAccount

    override func setUp() {
        items = MemoryKeychainItems()
    }

    private func plain(_ account: String, service: String = Keychain.service) -> Data? {
        items.items["\(service)|\(account)"]
    }

    func testMigrationKeepsTheOldItemAndReadsItOnce() {
        _ = items.write(Data("old".utf8), service, token)
        XCTAssertEqual(KeychainVault(items: items).load(service, token), Data("old".utf8))
        XCTAssertEqual(plain(token), Data("old".utf8))
        XCTAssertEqual(KeychainVault(items: items).load(service, token), Data("old".utf8))
        XCTAssertEqual(items.reads.filter { $0 == "\(service)|\(token)" }.count, 1)
    }

    func testChangedTokenReplacesBothCopiesWithoutReadingTheOldItem() throws {
        for account in [token, "account-1", "agent-endpoint-1"] {
            _ = items.write(Data("old".utf8), service, account)
            try KeychainVault(items: items).save(Data("new".utf8), service, account)
            XCTAssertEqual(plain(account), Data("new".utf8))
            XCTAssertEqual(KeychainVault(items: items).load(service, account), Data("new".utf8))
            XCTAssertFalse(items.reads.contains("\(service)|\(account)"))
        }
    }

    func testSignOutRemovesBothCopies() throws {
        let vault = KeychainVault(items: items)
        try vault.save(Data("t".utf8), service, "account-1")
        try vault.save(Data("pin".utf8), Keychain.lockService, "1")
        vault.delete(service, "account-1")
        vault.delete(Keychain.lockService, "1")
        XCTAssertNil(plain("account-1"))
        XCTAssertNil(plain("1", service: Keychain.lockService))
        let next = KeychainVault(items: items)
        XCTAssertNil(next.load(service, "account-1"))
        XCTAssertNil(next.load(Keychain.lockService, "1"))
    }

    func testItemsUnknownToTheOldVersionStayOnlyInTheVault() throws {
        let vault = KeychainVault(items: items)
        try vault.save(Data("t".utf8), service, "jira-token.1")
        XCTAssertNil(plain("jira-token.1"))
        _ = items.write(Data("k".utf8), "dev.pullyard.link", "identity")
        XCTAssertEqual(vault.load("dev.pullyard.link", "identity"), Data("k".utf8))
        XCTAssertNil(plain("identity", service: "dev.pullyard.link"))
    }
}

final class JiraLegacyCopyTests: XCTestCase {
    private var suite = ""
    private var store: UserDefaults!
    private var token: String?

    override func setUp() {
        suite = "JiraLegacyCopyTests." + UUID().uuidString
        store = UserDefaults(suiteName: suite)
        token = "old"
    }

    override func tearDown() {
        store.removePersistentDomain(forName: suite)
    }

    private var copy: JiraLegacyCopy {
        JiraLegacyCopy(defaults: store, saveToken: { self.token = $0 }, deleteToken: { self.token = nil })
    }

    func testFollowsOnlyTheMigratedConnection() {
        copy.link(to: "a")
        copy.update(JiraConnection(id: "b", name: "B", site: "https://b.atlassian.net", email: "b@b.co"), token: "b")
        copy.remove("b")
        XCTAssertEqual(token, "old")
        copy.update(JiraConnection(id: "a", name: "A", site: "https://a.atlassian.net", email: "a@a.co"), token: "new")
        XCTAssertEqual(token, "new")
        XCTAssertEqual(store.string(forKey: "jira.site"), "https://a.atlassian.net")
        XCTAssertEqual(store.string(forKey: "jira.email"), "a@a.co")
    }

    func testRemovingTheMigratedConnectionRemovesTheOldToken() {
        store.set(true, forKey: "jira.hasToken")
        copy.link(to: "a")
        copy.remove("a")
        XCTAssertNil(token)
        XCTAssertFalse(store.bool(forKey: "jira.hasToken"))
    }
}
