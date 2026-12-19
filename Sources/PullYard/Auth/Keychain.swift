import Foundation
import Security

enum Keychain {
    private static let service = "dev.vaache.shipyard"
    private static let vaultAccount = "vault"
    private static let legacyService = "dev.vaache.githublite"
    private static let legacyCheckedKey = "legacyKeychainChecked"
    static let defaultAccount = "github-token"

    private static let lock = NSLock()
    private static var entries: [String: Data]?
    private static var probed: Set<String> = []

    static func save(_ token: String, account: String = defaultAccount) throws {
        try saveData(Data(token.utf8), account: account)
    }

    static func load(account: String = defaultAccount) -> String? {
        if let data = loadData(account: account) { return String(data: data, encoding: .utf8) }
        guard account == defaultAccount else { return nil }
        guard !UserDefaults.standard.bool(forKey: legacyCheckedKey) else { return nil }
        UserDefaults.standard.set(true, forKey: legacyCheckedKey)
        guard let data = readItem(legacyService, defaultAccount).data, let token = String(data: data, encoding: .utf8) else { return nil }
        try? save(token)
        return token
    }

    static func delete(account: String = defaultAccount) {
        deleteData(account: account)
    }

    static func loadData(account: String, service itemService: String = service) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard var vault = vault() else { return nil }
        let key = key(itemService, account)
        if let value = vault[key] { return value }
        guard probed.insert(key).inserted, let old = readItem(itemService, account).data else { return nil }
        vault[key] = old
        entries = vault
        if persist(vault) { SecItemDelete(base(itemService, account) as CFDictionary) }
        return old
    }

    static func saveData(_ data: Data, account: String, service itemService: String = service) throws {
        lock.lock()
        defer { lock.unlock() }
        guard var vault = vault() else { throw APIError(message: "Could not save to Keychain: access was denied") }
        let key = key(itemService, account)
        vault[key] = data
        probed.insert(key)
        let status = write(vault)
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            throw APIError(message: "Could not save to Keychain: \(reason)")
        }
        entries = vault
        SecItemDelete(base(itemService, account) as CFDictionary)
    }

    static func deleteData(account: String, service itemService: String = service) {
        lock.lock()
        defer { lock.unlock() }
        let key = key(itemService, account)
        probed.insert(key)
        SecItemDelete(base(itemService, account) as CFDictionary)
        guard var vault = vault(), vault.removeValue(forKey: key) != nil else { return }
        if persist(vault) { entries = vault }
    }

    private static func key(_ itemService: String, _ account: String) -> String {
        itemService == service ? account : "\(itemService)|\(account)"
    }

    private static func vault() -> [String: Data]? {
        if let entries { return entries }
        let read = readItem(service, vaultAccount)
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

    @discardableResult
    private static func persist(_ vault: [String: Data]) -> Bool {
        write(vault) == errSecSuccess
    }

    private static func write(_ vault: [String: Data]) -> OSStatus {
        guard let data = try? JSONEncoder().encode(vault) else { return errSecParam }
        let update = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock] as [String: Any]
        var status = SecItemUpdate(base(service, vaultAccount) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var query = base(service, vaultAccount)
            query.merge(update) { $1 }
            status = SecItemAdd(query as CFDictionary, nil)
        }
        return status
    }

    private static func base(_ itemService: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: itemService,
         kSecAttrAccount as String: account]
    }

    private static func readItem(_ itemService: String, _ account: String) -> (status: OSStatus, data: Data?) {
        var query = base(itemService, account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, status == errSecSuccess ? result as? Data : nil)
    }
}
