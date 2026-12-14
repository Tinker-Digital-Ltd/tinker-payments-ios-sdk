import Foundation
import Security

protocol TokenStore: Sendable {
    func load() -> String?
    func save(_ token: String?)
}

protocol KeychainBackend: Sendable {
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    func add(_ item: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SecItemBackend: KeychainBackend {
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus { SecItemUpdate(query as CFDictionary, attributes as CFDictionary) }
    func add(_ item: [String: Any]) -> OSStatus { SecItemAdd(item as CFDictionary, nil) }
    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

struct KeychainTokenStore: TokenStore {
    let account: String
    var backend: KeychainBackend = SecItemBackend()

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.tinkerpayments.sdk",
         kSecAttrAccount as String: account]
    }

    func load() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data, !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ token: String?) {
        guard let token else {
            let status = backend.delete(query)
            if status != errSecSuccess && status != errSecItemNotFound { _ = backend.update(query, [kSecValueData as String: Data()]) }
            return
        }
        let value: [String: Any] = [kSecValueData as String: Data(token.utf8), kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        guard backend.update(query, value) == errSecItemNotFound else { return }
        _ = backend.add(query.merging(value) { $1 })
    }
}
