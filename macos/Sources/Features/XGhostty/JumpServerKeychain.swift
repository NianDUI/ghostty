#if XGHOSTTY
import Foundation
import Security

protocol JumpLoginStorage {
    func read() -> Data?
    @discardableResult func write(_ data: Data?) -> Bool
}

/// Keep OAuth credentials out of the SSH password vault and workspace backups.
struct JumpServerKeychain: JumpLoginStorage {
    let origin: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "top.niandui.xghostty.jumpserver.oauth",
         kSecAttrAccount as String: origin]
    }

    func read() -> Data? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    func write(_ data: Data?) -> Bool {
        guard let data else {
            let result = SecItemDelete(query as CFDictionary)
            return result == errSecSuccess || result == errSecItemNotFound
        }
        let fields = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
#endif
