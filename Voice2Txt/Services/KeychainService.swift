import Foundation
import Security

final class KeychainService {
    static let shared = KeychainService()
    private let account = "com.zhengma.Voice2Txt"

    /// In-memory cache to avoid repeated Keychain queries (and auth prompts)
    private var cache: [String: String?] = [:]

    private init() {}

    /// Pre-warm cache for all known keys so the app only hits Keychain once at launch
    func warmUp(services: [String]) {
        for service in services {
            if cache[service] == nil {
                cache[service] = fetchFromKeychain(service: service)
            }
        }
    }

    func store(value: String, service: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }

        // Delete existing item first
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.storeFailed(status)
        }

        // Update cache
        cache[service] = value
    }

    func fetch(service: String) -> String? {
        // Check cache first
        if let cached = cache[service] {
            return cached
        }
        let value = fetchFromKeychain(service: service)
        cache[service] = value
        return value
    }

    func delete(service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
        cache[service] = .some(nil)
    }

    // MARK: - Private

    private func fetchFromKeychain(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

enum KeychainError: LocalizedError {
    case encodingFailed
    case storeFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .encodingFailed: return "无法编码数据"
        case .storeFailed(let status): return "Keychain 存储失败 (\(status))"
        }
    }
}
