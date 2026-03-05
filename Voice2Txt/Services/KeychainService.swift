import Foundation
import Security

/// API key storage using a local JSON file instead of macOS Keychain.
/// Eliminates Keychain auth prompts that appear on every debug build due to code signature changes.
/// File stored at ~/Library/Application Support/Voice2Txt/apikeys.json with 0600 permissions.
final class KeychainService {
    static let shared = KeychainService()
    private let legacyAccount = "com.zhengma.Voice2Txt"

    private var keys: [String: String] = [:]

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voice2Txt", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("apikeys.json")
    }()

    private init() {
        loadFromFile()
    }

    /// Migrate any keys still in Keychain to file storage (silent, no prompts).
    func warmUp(services: [String]) {
        var migrated = false
        for service in services {
            if keys[service] == nil, let value = migrateFromKeychain(service: service) {
                keys[service] = value
                migrated = true
                NSLog("[KeychainService] Migrated '%@' from Keychain to file", service)
            }
        }
        if migrated { saveToFile() }
    }

    func store(value: String, service: String) throws {
        keys[service] = value
        saveToFile()
    }

    func fetch(service: String) -> String? {
        return keys[service]
    }

    func delete(service: String) {
        keys.removeValue(forKey: service)
        saveToFile()
    }

    // MARK: - Private

    private func loadFromFile() {
        guard let data = try? Data(contentsOf: fileURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        keys = dict
    }

    private func saveToFile() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(keys) else { return }
        try? data.write(to: fileURL, options: .atomic)
        // Restrictive permissions: owner read/write only
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }

    /// Silent Keychain fetch for one-time migration. Uses kSecUseAuthenticationUISkip
    /// so it never shows a prompt — returns nil if auth would be needed.
    private func migrateFromKeychain(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: legacyAccount,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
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
        case .storeFailed(let status): return "存储失败 (\(status))"
        }
    }
}
