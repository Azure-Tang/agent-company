import Foundation
import Security

protocol TokenStoring {
    func read(_ site: CompanySite) throws -> String?
    func save(_ token: String, for site: CompanySite) throws
    func remove(_ site: CompanySite) throws
}

struct TokenVault: TokenStoring {
    let service: String

    init(service: String = "app.agentcompany.ios.access") {
        self.service = service
    }

    private func query(_ site: CompanySite) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: site.origin
        ]
    }

    func read(_ site: CompanySite) throws -> String? {
        var query = query(site)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { throw ConnectionError.keychain }
        return value
    }

    func save(_ token: String, for site: CompanySite) throws {
        let key = query(site)
        let values: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let item = key.merging(values) { _, new in new }
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        }
        guard status == errSecSuccess else { throw ConnectionError.keychain }
    }

    func remove(_ site: CompanySite) throws {
        let status = SecItemDelete(query(site) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ConnectionError.keychain }
    }
}
