import Foundation
import Security

protocol KeychainItems {
    func read(_ service: String, _ account: String) -> (status: OSStatus, data: Data?)
    func write(_ data: Data, _ service: String, _ account: String) -> OSStatus
    func add(_ data: Data, _ service: String, _ account: String) -> OSStatus
    @discardableResult func delete(_ service: String, _ account: String) -> OSStatus
}

struct SystemKeychainItems: KeychainItems {
    func read(_ service: String, _ account: String) -> (status: OSStatus, data: Data?) {
        var query = base(service, account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, status == errSecSuccess ? result as? Data : nil)
    }

    func write(_ data: Data, _ service: String, _ account: String) -> OSStatus {
        let status = SecItemUpdate(base(service, account) as CFDictionary, content(data) as CFDictionary)
        return status == errSecItemNotFound ? add(data, service, account) : status
    }

    func add(_ data: Data, _ service: String, _ account: String) -> OSStatus {
        SecItemAdd(base(service, account).merging(content(data)) { $1 } as CFDictionary, nil)
    }

    func delete(_ service: String, _ account: String) -> OSStatus {
        SecItemDelete(base(service, account) as CFDictionary)
    }

    private func content(_ data: Data) -> [String: Any] {
        [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
    }

    private func base(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}

final class MemoryKeychainItems: KeychainItems {
    private(set) var items: [String: Data] = [:]
    private(set) var reads: [String] = []

    func read(_ service: String, _ account: String) -> (status: OSStatus, data: Data?) {
        reads.append("\(service)|\(account)")
        let data = items["\(service)|\(account)"]
        return (data == nil ? errSecItemNotFound : errSecSuccess, data)
    }

    func write(_ data: Data, _ service: String, _ account: String) -> OSStatus {
        items["\(service)|\(account)"] = data
        return errSecSuccess
    }

    func add(_ data: Data, _ service: String, _ account: String) -> OSStatus {
        guard items["\(service)|\(account)"] == nil else { return errSecDuplicateItem }
        return write(data, service, account)
    }

    func delete(_ service: String, _ account: String) -> OSStatus {
        items.removeValue(forKey: "\(service)|\(account)") == nil ? errSecItemNotFound : errSecSuccess
    }
}

enum Keychain {
    static let service = "dev.vaache.shipyard"
    static let lockService = "dev.vaache.shipyard.lock"
    private static let legacyService = "dev.vaache.githublite"
    private static let legacyCheckedKey = "legacyKeychainChecked"
    static let defaultAccount = "github-token"
    static let legacyJiraAccount = "jira-token"

    private static let items: KeychainItems = NSClassFromString("XCTestCase") == nil ? SystemKeychainItems() : MemoryKeychainItems()
    private static let vault = KeychainVault(items: items)

    static func save(_ token: String, account: String = defaultAccount) throws {
        try saveData(Data(token.utf8), account: account)
    }

    static func load(account: String = defaultAccount) -> String? {
        if let data = loadData(account: account) { return String(data: data, encoding: .utf8) }
        guard account == defaultAccount else { return nil }
        guard !UserDefaults.standard.bool(forKey: legacyCheckedKey) else { return nil }
        UserDefaults.standard.set(true, forKey: legacyCheckedKey)
        guard let data = items.read(legacyService, defaultAccount).data, let token = String(data: data, encoding: .utf8) else { return nil }
        try? save(token)
        return token
    }

    static func delete(account: String = defaultAccount) {
        deleteData(account: account)
    }

    static func loadData(account: String, service: String = service) -> Data? {
        vault.load(service, account)
    }

    static func saveData(_ data: Data, account: String, service: String = service) throws {
        try vault.save(data, service, account)
    }

    static func deleteData(account: String, service: String = service) {
        vault.delete(service, account)
    }
}

final class KeychainVault {
    static let account = "vault"

    private let items: KeychainItems
    private let lock = NSLock()
    private var entries: [String: Data]?
    private var probed: Set<String> = []

    init(items: KeychainItems) {
        self.items = items
    }

    static func keepsPlainCopy(_ service: String, _ account: String) -> Bool {
        if service == Keychain.lockService { return true }
        guard service == Keychain.service else { return false }
        return account == Keychain.defaultAccount || account == Keychain.legacyJiraAccount
            || account.hasPrefix("account-") || account.hasPrefix("agent-endpoint-")
    }

    func load(_ service: String, _ account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard var vault = vault() else { return nil }
        let key = key(service, account)
        if let value = vault[key] { return value }
        guard probed.insert(key).inserted, let old = items.read(service, account).data else { return nil }
        vault[key] = old
        entries = vault
        if persist(vault) == errSecSuccess, !Self.keepsPlainCopy(service, account) { items.delete(service, account) }
        return old
    }

    func save(_ data: Data, _ service: String, _ account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard var vault = vault() else { throw APIError(message: "Could not save to Keychain: access was denied") }
        let key = key(service, account)
        vault[key] = data
        probed.insert(key)
        let status = persist(vault)
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            throw APIError(message: "Could not save to Keychain: \(reason)")
        }
        entries = vault
        items.delete(service, account)
        if Self.keepsPlainCopy(service, account) { _ = items.add(data, service, account) }
    }

    func delete(_ service: String, _ account: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = key(service, account)
        probed.insert(key)
        items.delete(service, account)
        guard var vault = vault(), vault.removeValue(forKey: key) != nil else { return }
        if persist(vault) == errSecSuccess { entries = vault }
    }

    private func key(_ service: String, _ account: String) -> String {
        service == Keychain.service ? account : "\(service)|\(account)"
    }

    private func vault() -> [String: Data]? {
        if let entries { return entries }
        let read = items.read(Keychain.service, Self.account)
        switch read.status {
        case errSecSuccess:
            guard let data = read.data, let decoded = try? JSONDecoder().decode([String: Data].self, from: data) else { return nil }
            entries = decoded
        case errSecItemNotFound:
            entries = [:]
        default:
            return nil
        }
        return entries
    }

    private func persist(_ vault: [String: Data]) -> OSStatus {
        guard let data = try? JSONEncoder().encode(vault) else { return errSecParam }
        return items.write(data, Keychain.service, Self.account)
    }
}
