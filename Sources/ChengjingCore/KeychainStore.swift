import Foundation
import Security

public enum KeychainStoreError: Error, Equatable, Sendable {
    case invalidKeyFormat
    case accessDeniedOrLocked
    case saveFailed(OSStatus)
    case deleteFailed(OSStatus)
}

public protocol APIKeyStoring: Sendable {
    func hasKey() -> Bool
    func readKey() throws -> String?
    func saveKey(_ rawKey: String) throws
    func deleteKey() throws
    var keyRevision: Int { get }
}

/// Stores OpenRouter API Key exclusively in macOS Keychain (non-synchronizable Generic Password).
/// Never writes to UserDefaults/settings JSON or logs (Spec §15.3).
public final class KeychainStore: APIKeyStoring, @unchecked Sendable {
    private let service: String
    private let account: String
    private let lock = NSLock()
    private var _keyRevision: Int = 0

    public init(
        service: String = "\(AppMetadata.bundleIdentifier).openrouter",
        account: String = "openrouter-api-key"
    ) {
        self.service = service
        self.account = account
    }

    public var keyRevision: Int {
        lock.lock()
        defer { lock.unlock() }
        return _keyRevision
    }

    public static func sanitizeAndValidate(_ rawKey: String) throws -> String {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KeychainStoreError.invalidKeyFormat
        }
        // Reject embedded newlines, tabs, or any control characters.
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x21 || scalar.value == 0x7F {
                throw KeychainStoreError.invalidKeyFormat
            }
        }
        return trimmed
    }

    public func hasKey() -> Bool {
        var query = baseQuery()
        query[kSecReturnData as String] = false
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    public func readKey() throws -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        if status == errSecInteractionNotAllowed || status == errSecAuthFailed || status == errSecUserCanceled {
            throw KeychainStoreError.accessDeniedOrLocked
        }
        guard status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw KeychainStoreError.accessDeniedOrLocked
        }
        return key
    }

    public func saveKey(_ rawKey: String) throws {
        let clean = try Self.sanitizeAndValidate(rawKey)
        guard let data = clean.data(using: .utf8) else {
            throw KeychainStoreError.invalidKeyFormat
        }

        // Update in place first so failure preserves any existing key (Spec §06.4).
        let query = baseQuery()
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            bumpRevision()
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery()
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                bumpRevision()
                return
            }
            if addStatus == errSecInteractionNotAllowed || addStatus == errSecAuthFailed {
                throw KeychainStoreError.accessDeniedOrLocked
            }
            throw KeychainStoreError.saveFailed(addStatus)
        }
        if updateStatus == errSecInteractionNotAllowed || updateStatus == errSecAuthFailed {
            throw KeychainStoreError.accessDeniedOrLocked
        }
        throw KeychainStoreError.saveFailed(updateStatus)
    }

    public func deleteKey() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            bumpRevision()
            return
        }
        throw KeychainStoreError.deleteFailed(status)
    }

    private func bumpRevision() {
        lock.lock()
        _keyRevision += 1
        lock.unlock()
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }
}
