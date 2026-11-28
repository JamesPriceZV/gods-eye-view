import Foundation
import Security

protocol ChatGPTCredentialStorage: Sendable {
    func load() throws -> Data?
    func save(_ bytes: Data) throws
}

struct ChatGPTKeychain: ChatGPTCredentialStorage {
    private var identity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.zincoverde.godseyeview.siwc",
            kSecAttrAccount as String: "local-accounts-v1",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
    }

    func load() throws -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var output: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &output)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = output as? Data
        else { throw ChatGPTAccountError.storageUnavailable }
        return bytes
    }

    func save(_ bytes: Data) throws {
        let update = [kSecValueData as String: bytes]
        let status = SecItemUpdate(identity as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw ChatGPTAccountError.storageUnavailable }
        var record = identity
        record[kSecValueData as String] = bytes
        record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(record as CFDictionary, nil) == errSecSuccess
        else { throw ChatGPTAccountError.storageUnavailable }
    }
}
